
const main = (config, profileName) => {
  // ============================================================
  // 0. 自定义区
  // ============================================================

  const customDirectList = [
    "deepseek.com",

    // 腾讯 / 微信
    "qq.com", "qpic.cn", "qlogo.cn",
    "gtimg.com", "servicewechat.com", "tenpay.com",

    // 阿里 / 淘宝
    "taobao.com", "tmall.com", "alicdn.com", "aliyun.com",

    // 京东
    "jd.com", "360buyimg.com", "jdstatic.com",

    // B站
    "bilibili.com", "bilivideo.com", "bilivideo.cn", "b23.tv",

    // 抖音 / 字节
    "douyin.com", "douyincdn.com", "douyinvod.com",
    "douyinpic.com", "douyinstatic.com", "iesdouyin.com",
    "snssdk.com", "amemv.com",
    "pstatp.com", "byteimg.com",
    "bytedance.com", "bytedance.net", "bytecdn.cn",
    "toutiao.com", "toutiaoimg.com", "toutiaostatic.com",
    "ixigua.com", "zijieapi.com",
    "feelgood.cn", "douyinliving.com",

    // 知乎 / 网易 / 新浪
    "zhihu.com", "zhimg.com",
    "163.com", "netease.com",
    "weibo.com", "weibo.cn", "sinaimg.cn",

    // 百度
    "baidu.com", "bdstatic.com"
  ];

  const customProxyList = [];

  const unique = (arr) => [...new Set(arr)];

  // ============================================================
  // 1. 节点清洗与同名处理
  // ============================================================

  const rawProxies = Array.isArray(config.proxies)
    ? config.proxies
    : [];

  const invalidKeywords = [
    "剩余流量", "套餐到期", "距离下次",
    "官网", "地址", "重置", "过期",
    "Expire", "Traffic", "维护",
    "故障", "下线", "测试"
  ];

  const filteredProxies = rawProxies.filter((p) =>
    p &&
    typeof p.name === "string" &&
    p.name.trim() &&
    !invalidKeywords.some((kw) =>
      p.name.toLowerCase().includes(kw.toLowerCase())
    )
  );

  // 节点名称必须唯一。
  // 不修改名称，避免破坏机场原有 dialer-proxy 引用。
  // 同名时保留第一个，后续同名节点不再加入配置。
  const seenNodeNames = new Set();
  const validProxies = [];

  filteredProxies.forEach((p) => {
    if (seenNodeNames.has(p.name)) return;

    seenNodeNames.add(p.name);
    validProxies.push(p);
  });

  const validNodeNames = new Set(
    validProxies.map((p) => p.name)
  );

  const oldGroupNames = new Set(
    (Array.isArray(config["proxy-groups"])
      ? config["proxy-groups"]
      : []
    )
      .filter((g) => g && typeof g.name === "string")
      .map((g) => g.name)
  );

  const normalNodes = [];
  const relayNodes = [];
  const manualRelayNodes = [];

  // 不改机场节点名称。
  // 不改机场已有 dialer-proxy。
  // 不强制修改 UDP。
  validProxies.forEach((p) => {
    if (!p["ip-version"]) {
      p["ip-version"] = "ipv4-prefer";
    }

    const originalDialer = p["dialer-proxy"];

    const nameHasRelay =
      p.name.includes("链式代理") ||
      p.name.includes("链式落地");

    // 注意：这里用 oldGroupNames（原始旧组全集）判断 dialer-proxy 是否有效，
    // 而不是最终的 retainedGroupNames（会删除部分旧组）。
    //
    // 边缘情况：如果 dialer-proxy 指向一个"原始存在但后续被 section 10 删除的旧组"，
    // 这里会保留引用，最终可能引用断裂。发生概率极低（机场不会把 dialer-proxy
    // 指向会被删除的旧组），可接受。
    //
    // 如果想彻底修复，需要把这段检查移到 section 10 之后（架构调整）。
    if (
      typeof p["dialer-proxy"] === "string" &&
      p["dialer-proxy"] &&
      !validNodeNames.has(p["dialer-proxy"]) &&
      !oldGroupNames.has(p["dialer-proxy"]) &&
      ![
        "DIRECT",
        "REJECT",
        "REJECT-DROP",
        "PASS"
      ].includes(p["dialer-proxy"]) &&
      p["dialer-proxy"] !== "🚀 链式前置"
    ) {
      // 引用目标已经不存在，删除失效引用。
      delete p["dialer-proxy"];
    }

    const hasOriginalDialer =
      Boolean(p["dialer-proxy"]) &&
      !(
        !originalDialer &&
        nameHasRelay
      );

    if (hasOriginalDialer) {
      // 机场原生链式节点，保持原有拓扑。
      relayNodes.push(p.name);
    } else if (nameHasRelay) {
      // 只有明确命名为链式节点且没有原生 dialer-proxy，
      // 才交给脚本的前置代理组。
      p["dialer-proxy"] = "🚀 链式前置";

      relayNodes.push(p.name);
      manualRelayNodes.push(p.name);
    } else {
      normalNodes.push(p.name);
    }
  });

  config.proxies = validProxies;

  const allNormal = normalNodes.length
    ? unique(normalNodes)
    : ["DIRECT"];

  const allRelay = relayNodes.length
    ? unique(relayNodes)
    : allNormal;

  const hasRelay = relayNodes.length > 0;
  const hasManualRelay = manualRelayNodes.length > 0;

  // ============================================================
  // 2. 地区识别
  // ============================================================

  const matchKeywords = (name, kws) => {
    const text = String(name).toLowerCase();

    return kws.some((k) => {
      const lower = k.toLowerCase();

      const boundary = {
        us: "us(?:a)?",
        de: "de(?:u)?",
        hk: "hk",
        tw: "tw",
        jp: "jp",
        sg: "sg",
        ru: "ru(?:s)?",

        // 保留 CN2 排除保护。
        cn: "cn(?!2)",

        isp: "isp"
      }[lower];

      if (boundary) {
        return new RegExp(
          "(^|[^a-z])" + boundary + "($|[^a-z])",
          "i"
        ).test(text);
      }

      return text.includes(lower);
    });
  };

  const regions = [
    {
      group: "🇭🇰 香港节点",
      speed: "⚡️ 🇭🇰 香港 - 自动测速",
      kw: ["香港", "HK", "Hong Kong", "HongKong"]
    },
    {
      group: "🇹🇼 台湾节点",
      speed: "⚡️ 🇹🇼 台湾 - 自动测速",
      kw: ["台湾", "TW", "Taiwan", "Taipei", "新北", "彰化"]
    },
    {
      group: "🇺🇸 美国节点",
      speed: "⚡️ 🇺🇸 美国 - 自动测速",
      kw: [
        "美国", "US", "United States", "America",
        "Los Angeles", "San Jose", "Seattle",
        "Dallas", "Chicago", "New York", "Silicon",
        "凤凰城", "圣何塞", "洛杉矶", "西雅图"
      ]
    },
    {
      group: "🇩🇪 德国节点",
      speed: "⚡️ 🇩🇪 德国 - 自动测速",
      kw: ["德国", "DE", "Germany", "Frankfurt", "法兰克福"]
    },
    {
      group: "🇯🇵 日本节点",
      speed: "⚡️ 🇯🇵 日本 - 自动测速",
      kw: ["日本", "JP", "Japan", "Tokyo", "Osaka", "东京", "大阪"]
    },
    {
      group: "🇸🇬 新加坡节点",
      speed: "⚡️ 🇸🇬 新加坡 - 自动测速",
      kw: ["新加坡", "SG", "Singapore", "狮城"]
    }
  ];

  const generalTestUrl =
    "http://www.gstatic.com/generate_204";

  const aiTestUrl =
    "https://ios.chat.openai.com/public-api/mobile/server_status/v1";

  const createSelectGroup = (name, proxies) => ({
    name,
    type: "select",
    proxies: unique(proxies),
    "interrupt-exist-connections": false
  });

  const createTestGroup = (
    name,
    type,
    proxies,
    hidden = false,
    customUrl = generalTestUrl,
    extra = {}
  ) => ({
    name,
    type,
    proxies: unique(proxies),
    hidden,
    url: customUrl,
    interval: 900,
    ...(type === "url-test" ? { tolerance: 50 } : {}),
    "interrupt-exist-connections": false,
    ...extra
  });

  const activeRegionGroups = [];
  const regionGroupObjects = [];
  const allKnownKw = [];

  regions.forEach(({ group, speed, kw }) => {
    allKnownKw.push(...kw);

    const matched = normalNodes.filter((n) =>
      matchKeywords(n, kw)
    );

    if (!matched.length) return;

    activeRegionGroups.push(group);

    regionGroupObjects.push(
      createSelectGroup(group, [speed, ...matched])
    );

    regionGroupObjects.push(
      createTestGroup(
        speed,
        "url-test",
        matched,
        true
      )
    );
  });

  const otherNodes = normalNodes.filter(
    (n) => !matchKeywords(n, allKnownKw)
  );

  if (otherNodes.length) {
    activeRegionGroups.push("🌐 其他地区");

    regionGroupObjects.push(
      createSelectGroup(
        "🌐 其他地区",
        ["⚡️ 🌐 其他 - 自动测速", ...otherNodes]
      )
    );

    regionGroupObjects.push(
      createTestGroup(
        "⚡️ 🌐 其他 - 自动测速",
        "url-test",
        otherNodes,
        true
      )
    );
  }

  // ============================================================
  // 3. AI 节点筛选
  // ============================================================

  const aiExcludeKw = [
    "香港", "HK", "Hong Kong", "HongKong",
    "回国", "Domestic",
    "俄罗斯", "RU", "Russia"
  ];

  const aiChinaKw = ["China", "CN"];

  const taiwanKw = [
    "台湾", "TW", "Taiwan", "Taipei"
  ];

  // 台湾只豁免 China/CN 标记。
  // 香港、俄罗斯、回国等排除条件仍然有效。
  const aiCandidateNodes = normalNodes.filter((n) => {
    if (matchKeywords(n, aiExcludeKw)) {
      return false;
    }

    const isTaiwan = matchKeywords(n, taiwanKw);
    const hasChinaTag = matchKeywords(n, aiChinaKw);

    if (hasChinaTag && !isTaiwan) {
      return false;
    }

    return true;
  });

  // AI 只保留一个自动测速分支。
  // 不再创建家宽、原生、其他三层组。
  // 不再创建 AI 自动降级组。
  const aiGroup = aiCandidateNodes.length
    ? createTestGroup(
        "🤖 智能 AI",
        "url-test",
        aiCandidateNodes,
        false,
        aiTestUrl,
        {
          "expected-status": "200-299",
          "max-failed-times": 5
        }
      )
    : createSelectGroup(
        "🤖 智能 AI",
        ["REJECT"]
      );

  // ============================================================
  // 4. 全局配置
  // ============================================================

  config["mode"] = "rule";
  config["log-level"] = "warning";
  config["ipv6"] = true;
  config["tcp-concurrent"] = false;
  config["unified-delay"] = true;
  config["find-process-mode"] = "off";

  config["profile"] = Object.assign(
    {},
    config.profile || {},
    {
      "store-selected": true,
      "store-fake-ip": true
    }
  );

  // ============================================================
  // 5. TUN
  // ============================================================

  config["tun"] = Object.assign(
    {},
    config.tun || {},
    {
      enable: true,
      stack: "mips",
      mtu: 1500,
      "auto-route": true,
      "auto-detect-interface": true,
      "strict-route": true,
      "dns-hijack": ["any:53", "tcp://any:53"]
    }
  );

  // ============================================================
  // 6. Geo 数据库
  // ============================================================

  const geoxBase =
    "https://fastly.jsdelivr.net/gh/MetaCubeX/meta-rules-dat@release/";

  config["geox-url"] = Object.assign(
    {},
    config["geox-url"] || {},
    {
      geoip: geoxBase + "geoip.dat",
      geosite: geoxBase + "geosite.dat",
      mmdb: geoxBase + "country.mmdb",
      asn: geoxBase + "GeoLite2-ASN.mmdb"
    }
  );

  config["geo-auto-update"] = true;
  config["geo-update-interval"] = 168;

  // ============================================================
  // 7. Sniffer
  // ============================================================

  const oldSniffer = config.sniffer || {};
  const oldSniff = oldSniffer.sniff || {};

  config["sniffer"] = {
    ...oldSniffer,
    enable: true,
    "force-dns-mapping": false,
    "parse-pure-ip": true,
    "override-destination": false,

    sniff: {
      ...oldSniff,
      TLS: {
        ...(oldSniff.TLS || {}),
        ports: [443, 8443]
      },
      HTTP: {
        ...(oldSniff.HTTP || {}),
        ports: [80, "8080-8880"],
        "override-destination": false
      }
    },

    "skip-domain": unique([
      ...(Array.isArray(oldSniffer["skip-domain"])
        ? oldSniffer["skip-domain"]
        : []),

      "+.push.apple.com",
      "+.mijia.iot.mi.com",
      ...customDirectList.map((d) => "+." + d)
    ])
  };

  // ============================================================
  // 8. DNS
  // ============================================================

  const dnsGoogle =
    "https://8.8.8.8/dns-query#DNS";

  const dnsCloudflare =
    "https://1.1.1.1/dns-query#DNS";

  const cnDns = [
    "223.5.5.5",
    "119.29.29.29"
  ];

  const dohDns = [
    "https://dns.alidns.com/dns-query",
    "https://doh.pub/dns-query",
    "223.5.5.5"
  ];

  const oldDns = config.dns || {};

  const oldFakeIpFilter = Array.isArray(
    oldDns["fake-ip-filter"]
  )
    ? oldDns["fake-ip-filter"]
    : [];

  const oldNameserverPolicy =
    oldDns["nameserver-policy"] || {};

  const nameserverPolicy = {
    ...oldNameserverPolicy,

    "geosite:private": cnDns,
    "geosite:cn": cnDns,

    ...Object.fromEntries(
      customDirectList.map((d) => ["+." + d, cnDns])
    ),

    ...Object.fromEntries(
      customProxyList.map((d) => [
        "+." + d,
        [dnsGoogle, dnsCloudflare]
      ])
    ),

    "+.googleapis.com": [dnsGoogle, dnsCloudflare],
    "+.gstatic.com": [dnsGoogle, dnsCloudflare]
  };

  config["dns"] = {
    ...oldDns,

    enable: true,
    ipv6: true,
    "enhanced-mode": "fake-ip",
    "fake-ip-range": "198.18.0.1/16",
    "fake-ip-filter-mode": "blacklist",

    "fake-ip-filter": unique([
      ...oldFakeIpFilter,

      "geosite:private",
      "geosite:category-ntp",
      "*.lan",
      "*.local",
      "localhost",
      "*.arpa",
      "*.cn",
      "geosite:cn",

      ...customDirectList.map((d) => "+." + d)
    ]),

    "use-hosts": true,
    "use-system-hosts": true,

    "respect-rules": true,

    "default-nameserver": cnDns,
    "proxy-server-nameserver": dohDns,
    "direct-nameserver": cnDns,
    "direct-nameserver-follow-policy": true,

    nameserver: [
      dnsGoogle,
      dnsCloudflare
    ],

    "nameserver-policy": nameserverPolicy
  };

  // ============================================================
  // 9. 策略组
  // ============================================================

  const relayEntry = hasRelay
    ? ["🔗 链式落地"]
    : [];

  const appSelectList = unique([
    "♻️ 自动选择",
    "👋 手动切换",
    ...relayEntry,
    ...activeRegionGroups,
    ...allNormal,
    "DIRECT"
  ]);

  const relayGroups = [];

  if (hasRelay) {
    relayGroups.push(
      createSelectGroup(
        "🔗 链式落地",
        allRelay
      )
    );
  }

  if (hasManualRelay) {
    relayGroups.push(
      createSelectGroup(
        "🚀 链式前置",
        unique([
          "♻️ 自动选择",
          ...activeRegionGroups,
          ...normalNodes,
          "DIRECT"
        ])
      )
    );
  }

  const generatedGroups = [
    // DNS 出口组：DoH 的 #DNS 引用此组。
    createTestGroup(
      "DNS",
      "url-test",
      allNormal,
      true
    ),

    createSelectGroup(
      "🌍 总出口",
      [
        "♻️ 自动选择",
        "🔯 故障转移",
        "👋 手动切换",
        ...relayEntry,
        ...activeRegionGroups,
        "DIRECT"
      ]
    ),

    createSelectGroup(
      "👋 手动切换",
      unique([
        ...relayEntry,
        ...allNormal
      ])
    ),

    ...relayGroups,

    createTestGroup(
      "♻️ 自动选择",
      "url-test",
      allNormal,
      false
    ),

    createTestGroup(
      "🔯 故障转移",
      "fallback",
      allNormal,
      false
    ),

    createSelectGroup(
      "🎬 视频广告",
      ["DIRECT", "REJECT"]
    ),

    createSelectGroup(
      "🎥 流媒体",
      appSelectList
    ),

    createSelectGroup(
      "✈️ Telegram",
      appSelectList
    ),

    createSelectGroup(
      "🐙 GitHub",
      appSelectList
    ),

    // 唯一的 AI 自动测速组。
    aiGroup,

    createSelectGroup(
      "🐟 漏网之鱼",
      [
        "🌍 总出口",
        "♻️ 自动选择",
        "🔯 故障转移",
        "👋 手动切换",
        ...relayEntry,
        ...activeRegionGroups,
        "DIRECT"
      ]
    ),

    ...regionGroupObjects
  ];

  // ============================================================
  // 10. 清理旧策略组引用
  // ============================================================

  const generatedGroupNames = new Set(
    generatedGroups.map((g) => g.name)
  );

  const rawOldGroups = Array.isArray(config["proxy-groups"])
    ? config["proxy-groups"]
    : [];

  // 删除无名称、重复名称、与脚本生成组冲突的旧组。
  const oldGroupCandidates = [];
  const seenOldGroupNames = new Set();

  rawOldGroups.forEach((g) => {
    if (!g || typeof g.name !== "string" || !g.name) {
      return;
    }

    if (generatedGroupNames.has(g.name)) return;
    if (seenOldGroupNames.has(g.name)) return;

    seenOldGroupNames.add(g.name);
    oldGroupCandidates.push(g);
  });

  const builtInTargets = new Set([
    "DIRECT",
    "REJECT",
    "REJECT-DROP",
    "PASS",
    "COMPATIBLE",
    "GLOBAL"
  ]);

  // 递归验证旧策略组。
  // 先以节点、内置策略和脚本生成组作为有效基础，
  // 再逐层确认依赖这些对象的旧组。
  const retainedGroupNames = new Set([
    ...generatedGroupNames
  ]);

  let groupChanged = true;

  while (groupChanged) {
    groupChanged = false;

    oldGroupCandidates.forEach((g) => {
      if (retainedGroupNames.has(g.name)) return;

      const refs = Array.isArray(g.proxies)
        ? g.proxies
        : [];

      const hasValidReference =
        refs.some((name) =>
          validNodeNames.has(name) ||
          builtInTargets.has(name) ||
          retainedGroupNames.has(name)
        );

      const hasIncludeAll =
        g["include-all"] === true ||
        g["include-all-proxies"] === true;

      if (hasValidReference || hasIncludeAll) {
        retainedGroupNames.add(g.name);
        groupChanged = true;
      }
    });
  }

  const oldGroups = oldGroupCandidates
    .filter((g) => retainedGroupNames.has(g.name))
    .map((g) => {
      const refs = Array.isArray(g.proxies)
        ? g.proxies
        : [];

      return {
        ...g,
        proxies: unique(
          refs.filter((name) =>
            validNodeNames.has(name) ||
            builtInTargets.has(name) ||
            retainedGroupNames.has(name)
          )
        )
      };
    });

  config["proxy-groups"] = [
    ...oldGroups,
    ...generatedGroups
  ];


  // ============================================================
  // 11. 规则集
  // ============================================================

  const geositeBase =
    "https://fastly.jsdelivr.net/gh/MetaCubeX/meta-rules-dat@meta/geo/geosite/";

  const geoipBase =
    "https://fastly.jsdelivr.net/gh/MetaCubeX/meta-rules-dat@meta/geo/geoip/";

  const mrs = (base, file, behavior) => ({
    type: "http",
    format: "mrs",
    behavior,
    url: base + file + ".mrs",
    path: "./ruleset/" + file + ".mrs",
    interval: 86400
  });

  const generatedProviders = {
    ADS: mrs(
      geositeBase,
      "category-ads-all",
      "domain"
    ),

    AI: mrs(
      geositeBase,
      "category-ai-!cn",
      "domain"
    ),

    STREAM: mrs(
      geositeBase,
      "category-media",
      "domain"
    ),

    TELEGRAM_IP: mrs(
      geoipBase,
      "telegram",
      "ipcidr"
    ),

    CN_IP: mrs(
      geoipBase,
      "cn",
      "ipcidr"
    )
  };

  config["rule-providers"] = {
    ...(config["rule-providers"] || {}),
    ...generatedProviders
  };

  // ============================================================
  // 12. AI 域名规则
  // ============================================================

  const aiRules = [
    "DOMAIN-SUFFIX,x.ai,🤖 智能 AI",
    "DOMAIN-SUFFIX,grok.com,🤖 智能 AI",

    "DOMAIN-SUFFIX,openai.com,🤖 智能 AI",
    "DOMAIN-SUFFIX,chatgpt.com,🤖 智能 AI",
    "DOMAIN-SUFFIX,oaistatic.com,🤖 智能 AI",
    "DOMAIN-SUFFIX,oaiusercontent.com,🤖 智能 AI",

    "DOMAIN-SUFFIX,anthropic.com,🤖 智能 AI",
    "DOMAIN-SUFFIX,claude.ai,🤖 智能 AI",
    "DOMAIN-SUFFIX,claude.com,🤖 智能 AI",
    "DOMAIN-SUFFIX,claudeusercontent.com,🤖 智能 AI",
    "DOMAIN-SUFFIX,anthropicusercontent.com,🤖 智能 AI",

    "DOMAIN-SUFFIX,gemini.google.com,🤖 智能 AI",
    "DOMAIN-SUFFIX,aistudio.google.com,🤖 智能 AI",
    "DOMAIN-SUFFIX,generativelanguage.googleapis.com,🤖 智能 AI",
    "DOMAIN-SUFFIX,ai.google.dev,🤖 智能 AI",
    "DOMAIN-SUFFIX,makersuite.google.com,🤖 智能 AI",
    "DOMAIN-SUFFIX,notebooklm.google.com,🤖 智能 AI",

    "DOMAIN-SUFFIX,copilot.microsoft.com,🤖 智能 AI",
    "DOMAIN-SUFFIX,githubcopilot.com,🤖 智能 AI",

    "DOMAIN-SUFFIX,perplexity.ai,🤖 智能 AI",
    "DOMAIN-SUFFIX,pplx.ai,🤖 智能 AI",
    "DOMAIN-SUFFIX,mistral.ai,🤖 智能 AI",
    "DOMAIN-SUFFIX,poe.com,🤖 智能 AI",
    "DOMAIN-SUFFIX,character.ai,🤖 智能 AI",
    "DOMAIN-SUFFIX,huggingface.co,🤖 智能 AI",
    "DOMAIN-SUFFIX,replicate.com,🤖 智能 AI",
    "DOMAIN-SUFFIX,openrouter.ai,🤖 智能 AI",
    "DOMAIN-SUFFIX,groq.com,🤖 智能 AI",
    "DOMAIN-SUFFIX,cohere.com,🤖 智能 AI",
    "DOMAIN-SUFFIX,sora.com,🤖 智能 AI",
    "DOMAIN-SUFFIX,cursor.com,🤖 智能 AI",
    "DOMAIN-SUFFIX,cursor.sh,🤖 智能 AI",
    "DOMAIN-SUFFIX,codeium.com,🤖 智能 AI",

    "RULE-SET,AI,🤖 智能 AI"
  ];

  // ============================================================
  // 13. 主规则
  // ============================================================

  const baseRules = [
    // 本地地址直连
    "IP-CIDR,127.0.0.0/8,DIRECT,no-resolve",
    "IP-CIDR,10.0.0.0/8,DIRECT,no-resolve",
    "IP-CIDR,172.16.0.0/12,DIRECT,no-resolve",
    "IP-CIDR,192.168.0.0/16,DIRECT,no-resolve",
    "IP-CIDR,100.64.0.0/10,DIRECT,no-resolve",

    "IP-CIDR6,::1/128,DIRECT,no-resolve",
    "IP-CIDR6,fc00::/7,DIRECT,no-resolve",
    "IP-CIDR6,fe80::/10,DIRECT,no-resolve",

    "DOMAIN-SUFFIX,local,DIRECT",

    // WebRTC / STUN
    "DOMAIN,stun.l.google.com,REJECT-DROP",
    "DST-PORT,19302-19309,REJECT-DROP",

    // ADS 优先于自定义直连规则。
    "RULE-SET,ADS,🎬 视频广告",

    // 自定义代理（黑名单强制代理）
    ...customProxyList.map(
      (d) => "DOMAIN-SUFFIX," + d + ",🌍 总出口"
      ),
    // ★ 自定义直连（白名单直连，放在 STREAM 之前防止被截胡）
    ...customDirectList.map(
      (d) => "DOMAIN-SUFFIX," + d + ",DIRECT"
      ),

    // AI 规则优先于国内规则。
    ...aiRules,

    // Twitter / X
    "GEOSITE,twitter,🎥 流媒体",
    "DOMAIN-SUFFIX,x.com,🎥 流媒体",
    "DOMAIN-SUFFIX,twitter.com,🎥 流媒体",
    "DOMAIN-SUFFIX,t.co,🎥 流媒体",
    "DOMAIN-SUFFIX,twimg.com,🎥 流媒体",
    "DOMAIN-SUFFIX,pscp.tv,🎥 流媒体",

    // YouTube
    "GEOSITE,youtube,🎥 流媒体",
    "DOMAIN-SUFFIX,youtube.com,🎥 流媒体",
    "DOMAIN-SUFFIX,youtu.be,🎥 流媒体",
    "DOMAIN-SUFFIX,googlevideo.com,🎥 流媒体",
    "DOMAIN-SUFFIX,ytimg.com,🎥 流媒体",
    "DOMAIN-SUFFIX,ggpht.com,🎥 流媒体",
    "DOMAIN-SUFFIX,fonts.googleapis.com,🎥 流媒体",
    "RULE-SET,STREAM,🎥 流媒体",

    // Telegram
    "GEOSITE,telegram,✈️ Telegram",
    "DOMAIN-SUFFIX,t.me,✈️ Telegram",
    "DOMAIN-SUFFIX,tdesktop.com,✈️ Telegram",
    "DOMAIN-SUFFIX,telegra.ph,✈️ Telegram",
    "DOMAIN-SUFFIX,telegram.me,✈️ Telegram",
    "DOMAIN-SUFFIX,telegram.org,✈️ Telegram",
    "DOMAIN-SUFFIX,telesco.pe,✈️ Telegram",
    "RULE-SET,TELEGRAM_IP,✈️ Telegram,no-resolve",

    // GitHub
    "GEOSITE,github,🐙 GitHub",
    "DOMAIN-SUFFIX,github.com,🐙 GitHub",
    "DOMAIN-SUFFIX,githubusercontent.com,🐙 GitHub",
    "DOMAIN-SUFFIX,github.io,🐙 GitHub",
    "DOMAIN-SUFFIX,githubassets.com,🐙 GitHub",
    "DOMAIN-SUFFIX,ghcr.io,🐙 GitHub",

    // 国内规则
    "GEOSITE,cn,DIRECT",
    "DOMAIN-SUFFIX,cn,DIRECT",
    "RULE-SET,CN_IP,DIRECT,no-resolve",
    "GEOIP,CN,DIRECT,no-resolve"
  ];

  // ============================================================
  // 14. 旧规则引用检查
  // ============================================================

  const providerNames = new Set(
    Object.keys(config["rule-providers"] || {})
  );

  const availableTargets = new Set([
    ...retainedGroupNames,
    ...builtInTargets,
    ...validNodeNames
  ]);

    // 识别规则的策略组目标。
    // 普通规则目标位于第三字段，MATCH 目标位于第二字段。
  const getRuleTarget = (rule) => {
    if (typeof rule !== "string") return null;

    const fields = rule.split(",");
    const type = (fields[0] || "").trim().toUpperCase();

    if (type === "MATCH") {
    return fields[1]
      ? fields[1].trim()
      : null;
      }

    // ★ 关键修复：复杂逻辑规则的目标位置不固定（子表达式里含逗号），
    // 无法用 split(",") 精确解析。返回 null → 上层逻辑视为"未知目标"
    // → 上层逻辑会保留这条规则（因为 `target === null` 分支返回 true）
    if (
    type === "AND" ||
    type === "OR" ||
    type === "NOT" ||
    type === "SUB-RULE"
    ) {
    return null;
    }

    const targetTypes = new Set([
      "DOMAIN",
      "DOMAIN-SUFFIX",
      "DOMAIN-KEYWORD",
      "DOMAIN-REGEX",
      "GEOSITE",
      "GEOIP",
      "IP-CIDR",
      "IP-CIDR6",
      "IP-SUFFIX",
      "IP-ASN",
      "SRC-IP-CIDR",
      "SRC-IP-ASN",
      "SRC-PORT",
      "DST-PORT",
      "IN-PORT",
      "IN-TYPE",
      "IN-USER",
      "IN-NAME",
      "PROCESS-NAME",
      "PROCESS-PATH",
      "PROCESS-NAME-REGEX",
      "NETWORK",
      "RULE-SET"
    // ★ 删掉了 AND / OR / NOT / SUB-RULE
    // 它们已经在上面短路处理，不会再进 targetTypes 判断
  ]);

    if (!targetTypes.has(type)) {
    return null;
    }

    return fields[2]
    ? fields[2].trim()
    : null;
    };

    // 检查旧规则是否引用不存在的策略组或规则集。
const oldRules = Array.isArray(config.rules)
  ? config.rules.filter((rule) => {
      if (typeof rule !== "string") return false;

      const trimmed = rule.trim();

      if (!trimmed) return false;

      // 统一由脚本在最后添加 MATCH。
      if (/^MATCH,/i.test(trimmed)) {
        return false;
      }

      const fields = trimmed.split(",");
      const type = (fields[0] || "").trim().toUpperCase();

      // RULE-SET 的第二字段是规则集名称。
      if (type === "RULE-SET") {
        const provider = fields[1]
          ? fields[1].trim()
          : "";

        if (!providerNames.has(provider)) {
          return false;
        }
      }

      const target = getRuleTarget(trimmed);

      // 未识别的规则类型不擅自删除。
      if (target === null) {
        return true;
      }

      // 无目标或目标策略组已经不存在。
      if (!target || !availableTargets.has(target)) {
        return false;
      }

      return true;
    })
  : [];

  // ============================================================
  // 15. 合并最终规则
  // ============================================================

  config["rules"] = [
    ...baseRules,
    ...oldRules,
    "MATCH,🐟 漏网之鱼"
  ];

  return config;
};
