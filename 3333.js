// Mihomo 覆写脚本（修复版）
// 版本：v3 修复链式依赖与性能优化
// 修改摘要：保留被 dialer-proxy 或规则引用的旧组，清理其他无用订阅组；
// 保留节点原名和原有 UDP；启用 tcp-concurrent=true、sniffer.parse-pure-ip=false；
// 测速 interval=300；使用域名形式 DoH；修复旧规则引用。
const main = (config, profileName) => {
  // ============================
  // 0. 自定义区
  // ============================
  const customDirectList = [
    "deepseek.com",
    // 腾讯 / 微信
    "qq.com","qpic.cn","qlogo.cn",
    "gtimg.com","servicewechat.com","tenpay.com",
    // 阿里 / 淘宝
    "taobao.com","tmall.com","alicdn.com","aliyun.com",
    // 京东
    "jd.com","360buyimg.com","jdstatic.com",
    // B站
    "bilibili.com","bilivideo.com","bilivideo.cn","b23.tv",
    // 抖音 / 字节
    "douyin.com","douyincdn.com","douyinvod.com","douyinpic.com",
    "douyinstatic.com","iesdouyin.com","snssdk.com","amemv.com",
    "pstatp.com","byteimg.com","bytedance.com","bytedance.net","bytecdn.cn",
    "toutiao.com","toutiaoimg.com","toutiaostatic.com","ixigua.com",
    "zijieapi.com","feelgood.cn","douyinliving.com",
    // 知乎 / 网易 / 新浪
    "zhihu.com","zhimg.com","163.com","netease.com",
    "weibo.com","weibo.cn","sinaimg.cn",
    // 百度
    "baidu.com","bdstatic.com"
  ];

  const customProxyList = [];
  const unique = (arr) => [...new Set(arr)];

  // ============================
  // 1. 节点清洗与同名处理
  // ============================
  const rawProxies = Array.isArray(config.proxies) ? config.proxies : [];

  // 收集订阅自带策略组，供后续依赖判断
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

  // 筛选有效代理节点
  const invalidKeywords = [
    "剩余流量","套餐到期","距离下次","官网","地址",
    "重置","过期","Expire","Traffic","维护","故障","下线","测试"
  ];

  const filteredProxies = rawProxies.filter((p) =>
    p &&
    typeof p.name === "string" &&
    p.name.trim() &&
    !invalidKeywords.some((kw) =>
      p.name.toLowerCase().includes(kw)
    )
  );

  const seenNodeNames = new Set();
  const validProxies = [];

  filteredProxies.forEach((p) => {
    if (seenNodeNames.has(p.name)) return;
    seenNodeNames.add(p.name);
    validProxies.push(p);
  });

  const validNodeNames = new Set(validProxies.map((p) => p.name));

  // 内置目标集合
  const builtInTargets = new Set([
    "DIRECT",
    "REJECT",
    "REJECT-DROP",
    "PASS",
    "COMPATIBLE",
    "GLOBAL"
  ]);

  // 收集节点 dialer-proxy 引用的旧策略组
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

  // 若旧策略组自身也有 dialer-proxy，则将其引用组纳入依赖
  rawOldGroups.forEach((g) => {
    if (
      g &&
      g["dialer-proxy"] &&
      rawOldGroupMap.has(g["dialer-proxy"])
    ) {
      dialerRequiredGroupNames.add(g["dialer-proxy"]);
    }
  });

  const normalNodes = [];
  const relayNodes = [];
  const manualRelayNodes = [];

  // 清理无效 dialer-proxy 引用
  validProxies.forEach((p) => {
    if (!p["ip-version"]) {
      p["ip-version"] = "ipv4-prefer";
    }

    const originalDialer = p["dialer-proxy"];
    const nameHasRelay =
      p.name.includes("链式代理") ||
      p.name.includes("链式落地");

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
      !(!originalDialer && nameHasRelay);

    if (hasOriginalDialer) {
      relayNodes.push(p.name);
    } else if (nameHasRelay) {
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

  // ============================
  // 2. 地区分组
  // ============================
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
      kw: ["香港","HK","Hong Kong","HongKong"]
    },
    {
      group: "🇹🇼 台湾节点",
      speed: "⚡️ 🇹🇼 台湾 - 自动测速",
      kw: ["台湾","TW","Taiwan","Taipei","新北","彰化"]
    },
    {
      group: "🇺🇸 美国节点",
      speed: "⚡️ 🇺🇸 美国 - 自动测速",
      kw: [
        "美国","US","United States","America",
        "Los Angeles","San Jose","Seattle","Dallas",
        "Chicago","New York","Silicon",
        "凤凰城","圣何塞","洛杉矶","西雅图"
      ]
    },
    {
      group: "🇩🇪 德国节点",
      speed: "⚡️ 🇩🇪 德国 - 自动测速",
      kw: ["德国","DE","Germany","Frankfurt","法兰克福"]
    },
    {
      group: "🇯🇵 日本节点",
      speed: "⚡️ 🇯🇵 日本 - 自动测速",
      kw: ["日本","JP","Japan","Tokyo","Osaka","东京","大阪"]
    },
    {
      group: "🇸🇬 新加坡节点",
      speed: "⚡️ 🇸🇬 新加坡 - 自动测速",
      kw: ["新加坡","SG","Singapore","狮城"]
    }
  ];

  const generalTestUrl = "http://www.gstatic.com/generate_204";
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
    interval: 300,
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

    if (matched.length) {
      activeRegionGroups.push(group);
      regionGroupObjects.push(
        createSelectGroup(group, [speed, ...matched])
      );
      regionGroupObjects.push(
        createTestGroup(speed, "url-test", matched, true)
      );
    }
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

  // ============================
  // 3. AI 节点筛选
  // ============================
  const aiExcludeKw = [
    "香港","HK","Hong Kong","HongKong",
    "回国","Domestic","俄罗斯","RU","Russia"
  ];

  const aiChinaKw = ["China","CN"];
  const taiwanKw = ["台湾","TW","Taiwan","Taipei"];

  const aiCandidateNodes = normalNodes.filter((n) => {
    if (matchKeywords(n, aiExcludeKw)) return false;

    const isTaiwan = matchKeywords(n, taiwanKw);
    const hasChinaTag = matchKeywords(n, aiChinaKw);

    if (hasChinaTag && !isTaiwan) return false;

    return true;
  });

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
    : createSelectGroup("🤖 智能 AI", ["REJECT"]);

  // ============================
  // 4. 全局配置
  // ============================
  config["mode"] = "rule";
  config["log-level"] = "warning";
  config["ipv6"] = true;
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

  // ============================
  // 5. TUN
  // ============================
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

  // ============================
  // 6. Geo 数据库
  // ============================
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

  // ============================
  // 7. Sniffer
  // ============================
  const oldSniffer = config.sniffer || {};
  const oldSniff = oldSniffer.sniff || {};

  config["sniffer"] = {
    ...oldSniffer,
    enable: true,
    "force-dns-mapping": false,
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

  // ============================
  // 8. DNS
  // ============================
  const dnsGoogle = "https://8.8.8.8/dns-query#DNS";
  const dnsCloudflare = "https://1.1.1.1/dns-query#DNS";

  const cnDns = ["223.5.5.5", "119.29.29.29"];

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
    nameserver: [dnsGoogle, dnsCloudflare],
    "nameserver-policy": nameserverPolicy
  };

  // ============================
  // 9. 策略组
  // ============================
  const relayEntry = hasRelay ? ["🔗 链式落地"] : [];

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
      createSelectGroup("🔗 链式落地", allRelay)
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
    // DNS 出口组：DoH 的 #DNS 引用此组
    createTestGroup("DNS", "url-test", allNormal, true),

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
      unique([...relayEntry, ...allNormal])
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

  // ============================
  // 10. 清理旧策略组引用
  // 仅保留必要旧组及其依赖
  // ============================
  const generatedGroupNames = new Set(
    generatedGroups.map((g) => g.name)
  );

  // 收集原始策略组作为候选，去重
  const oldGroupCandidates = [];
  const seenOldGroupNames = new Set();

  rawOldGroups.forEach((g) => {
    if (!g || typeof g.name !== "string" || !g.name) {
      return;
    }

    if (
      generatedGroupNames.has(g.name) ||
      seenOldGroupNames.has(g.name)
    ) {
      return;
    }

    seenOldGroupNames.add(g.name);
    oldGroupCandidates.push(g);
  });

  const oldGroupCandidateMap = new Map(
    oldGroupCandidates.map((g) => [g.name, g])
  );

  const retainedGroupNames = new Set([
    ...generatedGroupNames
  ]);

  // 第一层：节点 dialer-proxy 直接引用的旧组
  const requiredOldGroupNames = new Set(
    [...dialerRequiredGroupNames].filter(
      (name) =>
        oldGroupCandidateMap.has(name) &&
        !generatedGroupNames.has(name)
    )
  );

  // 第二层：递归检查旧组的 proxies 和 dialer-proxy 依赖
  const pendingGroupNames = [
    ...requiredOldGroupNames
  ];

  while (pendingGroupNames.length) {
    const curr = pendingGroupNames.pop();

    if (!curr || retainedGroupNames.has(curr)) {
      continue;
    }

    const grp = oldGroupCandidateMap.get(curr);

    if (!grp) {
      continue;
    }

    retainedGroupNames.add(curr);

    const refs = Array.isArray(grp.proxies)
      ? grp.proxies
      : [];

    refs.forEach((n) => {
      if (
        typeof n === "string" &&
        oldGroupCandidateMap.has(n) &&
        !generatedGroupNames.has(n) &&
        !retainedGroupNames.has(n)
      ) {
        pendingGroupNames.push(n);
      }
    });

    // 旧策略组自己的 dialer-proxy 也属于依赖
    const dp = grp["dialer-proxy"];

    if (
      typeof dp === "string" &&
      oldGroupCandidateMap.has(dp) &&
      !generatedGroupNames.has(dp) &&
      !retainedGroupNames.has(dp)
    ) {
      pendingGroupNames.push(dp);
    }
  }

  // 保留组：清理无效成员引用
  const retainedOldGroups = oldGroupCandidates
    .filter((g) => retainedGroupNames.has(g.name))
    .map((g) => {
      const refs = Array.isArray(g.proxies)
        ? g.proxies
        : [];

      const cleaned = refs.filter((n) =>
        typeof n === "string" &&
        (
          validNodeNames.has(n) ||
          builtInTargets.has(n) ||
          generatedGroupNames.has(n) ||
          retainedGroupNames.has(n)
        )
      );

      const cleanedGroup = {
        ...g,
        proxies: unique(cleaned)
      };

      // 如果旧组 dialer-proxy 指向不存在的旧组，则删除该字段
      const dp = cleanedGroup["dialer-proxy"];

      if (
        typeof dp === "string" &&
        dp &&
        !validNodeNames.has(dp) &&
        !builtInTargets.has(dp) &&
        !generatedGroupNames.has(dp) &&
        !retainedGroupNames.has(dp)
      ) {
        delete cleanedGroup["dialer-proxy"];
      }

      return cleanedGroup;
    });

  // 合并：先放旧组，再放新生成组
  config["proxy-groups"] = [
    ...retainedOldGroups,
    ...generatedGroups
  ];

  // 最终可用策略组名称
  const availableGroupNames = new Set([
    ...generatedGroupNames,
    ...retainedOldGroups.map((g) => g.name)
  ]);

  // ============================
  // 11. 规则集
  // ============================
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

  // ============================
  // 12. AI 域名规则
  // ============================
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

  // ============================
  // 13. 主规则
  // ============================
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

    // WebRTC/STUN
    "DOMAIN,stun.l.google.com,REJECT-DROP",
    "DST-PORT,19302-19309,REJECT-DROP",

    // ADS 优先
    "RULE-SET,ADS,🎬 视频广告",

    // 自定义代理
    ...customProxyList.map(
      (d) => "DOMAIN-SUFFIX," + d + ",🌍 总出口"
    ),

    // 自定义直连
    ...customDirectList.map(
      (d) => "DOMAIN-SUFFIX," + d + ",DIRECT"
    ),

    // AI 域名规则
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

    // 国内直连规则
    "GEOSITE,cn,DIRECT",
    "DOMAIN-SUFFIX,cn,DIRECT",
    "RULE-SET,CN_IP,DIRECT,no-resolve",
    "GEOIP,CN,DIRECT,no-resolve"
  ];

  // ============================
  // 14. 旧规则引用检查
  // ============================
  const providerNames = new Set(
    Object.keys(config["rule-providers"] || {})
  );

  const availableTargets = new Set([
    ...availableGroupNames,
    ...builtInTargets,
    ...validNodeNames
  ]);

  const getRuleTarget = (rule) => {
    if (typeof rule !== "string") {
      return null;
    }

    const fields = rule.split(",");
    const type = (fields[0] || "").trim().toUpperCase();

    if (type === "MATCH") {
      return fields[1]
        ? fields[1].trim()
        : null;
    }

    if (
      ["AND", "OR", "NOT", "SUB-RULE"].includes(type)
    ) {
      return null;
    }

    const types = new Set([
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

    if (!types.has(type)) {
      return null;
    }

    return fields[2]
      ? fields[2].trim()
      : null;
  };

  const oldRules = Array.isArray(config.rules)
    ? config.rules.filter((rule) => {
        if (typeof rule !== "string") {
          return false;
        }

        const t = rule.trim();

        if (!t) {
          return false;
        }

        // 删除旧 MATCH，最终统一追加新的 MATCH
        if (/^MATCH,/i.test(t)) {
          return false;
        }

        const fields = t.split(",");
        const type = (fields[0] || "").trim().toUpperCase();

        // RULE-SET：检查规则集是否存在
        if (type === "RULE-SET") {
          const provider = fields[1]
            ? fields[1].trim()
            : "";

          if (!providerNames.has(provider)) {
            return false;
          }
        }

        const target = getRuleTarget(t);

        // 无法识别目标字段的复杂规则暂时保留
        if (target === null) {
          return true;
        }

        // 目标必须存在
        return target && availableTargets.has(target);
      })
    : [];

  // ============================
  // 15. 合并最终规则
  // ============================
  config["rules"] = [
    ...baseRules,
    ...oldRules,
    "MATCH,🐟 漏网之鱼"
  ];

  return config;
};
