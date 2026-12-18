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

  // 保存订阅原始策略组，供后续识别 dialer-proxy 依赖。
  const rawOldGroups = Array.isArray(config["proxy-groups"])
    ? config["proxy-groups"]
    : [];

  const rawOldGroupMap = new Map();

  rawOldGroups.forEach((g) => {
    if (g && typeof g.name === "string" && g.name) {
      if (!rawOldGroupMap.has(g.name)) {
        rawOldGroupMap.set(g.name, g);
      }
    }
  });

  const oldGroupNames = new Set(rawOldGroupMap.keys());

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

  const builtInTargets = new Set([
    "DIRECT",
    "REJECT",
    "REJECT-DROP",
    "PASS",
    "COMPATIBLE",
    "GLOBAL"
  ]);

  // ★ 核心修复：
  // 找出节点 dialer-proxy 所引用的订阅旧策略组。
  // 这些组不能在最终配置中被删除。
  const dialerRequiredGroupNames = new Set();

  validProxies.forEach((p) => {
    const dp = p["dialer-proxy"];

    if (
      typeof dp === "string" &&
      dp &&
      !validNodeNames.has(dp) &&
      !builtInTargets.has(dp) &&
      dp !== "🚀 链式前置" &&
      rawOldGroupMap.has(dp)
    ) {
      dialerRequiredGroupNames.add(dp);
    }
  });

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

    // 只有目标既不是有效节点、内置目标、原始订阅组，
    // 也不是脚本自建链式前置组时，才删除失效引用。
    if (
      typeof p["dialer-proxy"] === "string" &&
      p["dialer-proxy"] &&
      !validNodeNames.has(p["dialer-proxy"]) &&
      !oldGroupNames.has(p["dialer-proxy"]) &&
      !builtInTargets.has(p["dialer-proxy"]) &&
      p["dialer-proxy"] !== "🚀 链式前置"
    ) {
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

  // 主动启用 TCP 并发连接优化。
  config["tcp-concurrent"] = true;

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

    // 关闭纯 IP 流量嗅探，减少不必要的处理。
    "parse-pure-ip": false,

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

  // 使用官方域名形式的 DoH。
  // 不使用未经确认可用且可能存在证书匹配问题的 IP URL。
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
    "fake-ip-range6": "fc00::/18", 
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

  // 只保留 dialer-proxy 明确引用的旧组，
  // 以及这些旧组继续依赖的其他旧组。
  //
  // 不再像旧版本那样保留所有“只要有一个有效成员”的旧组。
  // 这样既能修复链式依赖，也能避免订阅策略组全部重新出现。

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

  const oldGroupCandidateMap = new Map(
    oldGroupCandidates.map((g) => [g.name, g])
  );

  const retainedGroupNames = new Set([
    ...generatedGroupNames
  ]);

  // 第一层：节点 dialer-proxy 直接引用的订阅旧组。
  const requiredOldGroupNames = new Set(
    [...dialerRequiredGroupNames].filter(
      (name) =>
        oldGroupCandidateMap.has(name) &&
        !generatedGroupNames.has(name)
    )
  );

  // 第二层：递归收集这些旧组依赖的其他旧组。
  // 例如：节点 -> 入口组 -> 上级前置组。
  const pendingGroupNames = [...requiredOldGroupNames];

  while (pendingGroupNames.length) {
    const currentName = pendingGroupNames.pop();

    if (
      !currentName ||
      retainedGroupNames.has(currentName)
    ) {
      continue;
    }

    const currentGroup =
      oldGroupCandidateMap.get(currentName);

    if (!currentGroup) {
      continue;
    }

    retainedGroupNames.add(currentName);

    const refs = Array.isArray(currentGroup.proxies)
      ? currentGroup.proxies
      : [];

    refs.forEach((name) => {
      if (
        typeof name === "string" &&
        oldGroupCandidateMap.has(name) &&
        !generatedGroupNames.has(name) &&
        !retainedGroupNames.has(name)
      ) {
        pendingGroupNames.push(name);
      }
    });
  }

  // 保留组的成员只允许指向：
  // 1. 当前有效节点；
  // 2. Mihomo 内置目标；
  // 3. 脚本生成组；
  // 4. 本次递归确认需要保留的旧组。
  //
  // 无效节点和无效组引用会被清理。
  const retainedOldGroups = oldGroupCandidates
    .filter((g) => retainedGroupNames.has(g.name))
    .map((g) => {
      const refs = Array.isArray(g.proxies)
        ? g.proxies
        : [];

      const cleanedRefs = refs.filter((name) =>
        typeof name === "string" &&
        (
          validNodeNames.has(name) ||
          builtInTargets.has(name) ||
          generatedGroupNames.has(name) ||
          retainedGroupNames.has(name)
        )
      );

      return {
        ...g,
        proxies: unique(cleanedRefs)
      };
    });

  // 旧组放在生成组之前，确保 dialer-proxy 引用的组存在。
  config["proxy-groups"] = [
    ...retainedOldGroups,
    ...generatedGroups
  ];

  // 最终可用的策略组名称。
  const availableGroupNames = new Set([
    ...generatedGroupNames,
    ...retainedOldGroups.map((g) => g.name)
  ]);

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

    // 自定义直连（白名单直连，放在 STREAM 之前防止被截胡）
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
    ...availableGroupNames,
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

    // 复杂逻辑规则的目标位置不固定，
    // 不使用简单 split 结果误删合法规则。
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
