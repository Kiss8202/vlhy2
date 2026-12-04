const main = (config, profileName) => {
  // ================= 1. 动态读取订阅节点 & 重构“🔗 链式落地”与“🚀 链式前置” =================
  const rawProxies = Array.isArray(config.proxies) ? config.proxies : [];
  const infoKeywords = ["剩余流量", "套餐到期", "距离下次", "官网", "地址", "重置", "过期", "Expire", "Traffic"];

  const validProxies = rawProxies.filter(
    (p) => p && p.name && !infoKeywords.some((kw) => p.name.includes(kw))
  );

  const relayNodes = [];
  const normalNodes = [];

  validProxies.forEach((p) => {
    p["ip-version"] = "ipv4-first";

    if (p.name.includes("链式代理") || p.name.includes("链式落地") || p.name.includes("落地") || p["dialer-proxy"]) {
      let cleanName = p.name;
      ["链式代理 - ", "链式落地 - ", "落地 - "].forEach((prefix) => {
        if (cleanName.includes(prefix)) cleanName = cleanName.split(prefix).pop();
      });
      if (cleanName.startsWith("手动节点 - ")) {
        cleanName = cleanName.replace("手动节点 - ", "");
      }
      p.name = "🔗 链式落地 - " + cleanName.trim();
      p["dialer-proxy"] = "🚀 链式前置";
      relayNodes.push(p.name);
    } else {
      normalNodes.push(p.name);
    }
  });

  config.proxies = validProxies;

  const allNormal = normalNodes.length > 0 ? normalNodes : ["DIRECT"];
  const allRelay = relayNodes.length > 0 ? relayNodes : allNormal;

  // ================= 2. 国家/地区动态识别与测速组工厂 =================
  const matchKeywords = (name, keywords) =>
    keywords.some((kw) => name.toLowerCase().includes(kw.toLowerCase()));

  const regions = [
    { group: "🇭🇰 香港节点", speed: "⚡️ 🇭🇰 香港 - 自动测速", kw: ["港", "HK", "Hong Kong", "HongKong"] },
    { group: "🇹🇼 台湾节点", speed: "⚡️ 🇹🇼 台湾 - 自动测速", kw: ["台", "TW", "Taiwan", "Taipei", "新北", "彰化"] },
    { group: "🇺🇸 美国节点", speed: "⚡️ 🇺🇸 美国 - 自动测速", kw: ["美", "US", "United States", "America", "Los Angeles", "San Jose", "Seattle", "Dallas", "Chicago", "New York", "Silicon", "凤凰城", "圣何塞", "洛杉矶", "西雅图"] },
    { group: "🇩🇪 德国节点", speed: "⚡️ 🇩🇪 德国 - 自动测速", kw: ["德", "DE", "Germany", "Frankfurt", "法兰克福"] },
    { group: "🇯🇵 日本节点", speed: "⚡️ 🇯🇵 日本 - 自动测速", kw: ["日", "JP", "Japan", "Tokyo", "Osaka", "东京", "大阪"] },
    { group: "🇸🇬 新加坡节点", speed: "⚡️ 🇸🇬 新加坡 - 自动测速", kw: ["新", "SG", "Singapore", "狮城"] }
  ];

  const activeRegionGroups = [];
  const regionGroupObjects = [];
  const allKnownKw = [];

  // 防剪贴板吞链接：拆分协议头与路径
  const h = "https:/" + "/";
  const testUrl = "http:/" + "/www.gstatic" + ".com/generate_204";

  const createSelectGroup = (name, proxies) => ({
    name,
    type: "select",
    proxies,
    "interrupt-exist-connections": false
  });

  const createTestGroup = (name, type, proxies, hidden = false) => ({
    name,
    type,
    proxies,
    hidden,
    url: testUrl,
    interval: 300,
    tolerance: 50,
    "interrupt-exist-connections": false
  });

  regions.forEach(({ group, speed, kw }) => {
    allKnownKw.push(...kw);
    const matched = allNormal.filter((n) => matchKeywords(n, kw));
    if (matched.length > 0) {
      activeRegionGroups.push(group);
      regionGroupObjects.push(createSelectGroup(group, [speed, ...matched]));
      regionGroupObjects.push(createTestGroup(speed, "url-test", matched, true));
    }
  });

  const otherNodes = allNormal.filter((n) => !matchKeywords(n, allKnownKw));
  if (otherNodes.length > 0) {
    activeRegionGroups.push("🌐 其他地区");
    regionGroupObjects.push(createSelectGroup("🌐 其他地区", ["⚡️ 🌐 其他 - 自动测速", ...otherNodes]));
    regionGroupObjects.push(createTestGroup("⚡️ 🌐 其他 - 自动测速", "url-test", otherNodes, true));
  }

  const aiExcludeKw = ["港", "HK", "Hong Kong", "HongKong", "中", "CN", "回国", "Domestic"];
  const aiNodes = allNormal.filter((n) => !matchKeywords(n, aiExcludeKw));
  const finalAiNodes = aiNodes.length > 0 ? aiNodes : allNormal;

  // ================= 3. 顶层双栈入站 & 出站 IPv4 优先 + 防截断官方地理库 =================
  config["ipv6"] = true;
  config["ip-version"] = "ipv4-first";
  config["tcp-concurrent"] = false;
  config["unified-delay"] = true;

  const geoxBase = h + "gh-proxy" + ".com/" + h + "github" + ".com/MetaCubeX/meta-rules-dat/releases/latest/download/";
  config["geox-url"] = {
    geoip: geoxBase + "geoip.dat",
    geosite: geoxBase + "geosite.dat",
    mmdb: geoxBase + "country.mmdb",
    asn: geoxBase + "GeoLite2-ASN.mmdb"
  };

  config["sniffer"] = {
    enable: true,
    "force-dns-mapping": true,
    "parse-pure-ip": true,
    "override-destination": true,
    "force-dns-resolve": true,
    sniff: {
      TLS: { ports: [443, 8443] },
      HTTP: { ports: [80, "8080-8880"], "override-destination": true },
      QUIC: { ports: [443] }
    },
    "skip-domain": ["Mijia Cloud", "+.push.apple.com"]
  };

  // ================= 4. DNS 双栈优化配置 =================
  const dnsGoogle = h + "8.8.8.8" + "/dns-query#DNS";
  const dnsCloudflare = h + "1.1.1.1" + "/dns-query#DNS";

  config["dns"] = {
    enable: true,
    ipv6: true,
    "prefer-ipv4": true,
    "enhanced-mode": "fake-ip",
    "fake-ip-range": "198.18.0.1/16",
    "fake-ip-filter-mode": "blacklist",
    "fake-ip-filter": [
      "geosite:private",
      "geosite:category-ntp",
      "*.lan",
      "*.local",
      "localhost",
      "*.arpa",
      "*.cn"
    ],
    "use-hosts": true,
    "use-system-hosts": true,
    "respect-rules": true,
    "default-nameserver": ["223.5.5.5", "119.29.29.29"],
    "proxy-server-nameserver": ["223.5.5.5", "119.29.29.29"],
    "direct-nameserver": ["223.5.5.5", "119.29.29.29"],
    "direct-nameserver-follow-policy": true,
    nameserver: [dnsGoogle, dnsCloudflare],
    "nameserver-policy": {
      "geosite:private": ["223.5.5.5", "119.29.29.29"],
      "geosite:cn": ["223.5.5.5", "119.29.29.29"],
      "geosite:geolocation-!cn": [dnsGoogle, dnsCloudflare]
    },
    fallback: [],
    "fallback-filter": {
      geoip: true,
      "geoip-code": "CN",
      ipcidr: ["240.0.0.0/4", "0.0.0.0/32", "127.0.0.0/8", "100.64.0.0/10"]
    }
  };
    // ================= 5. 全量接管策略组（已移除 Apple/Microsoft，合并 X 至流媒体，新增 TG & GitHub） =================
  const aiSelectList = [
    "🤖 AI 自动",
    "🤖 AI 故障转移",
    "👋 手动切换",
    "🔗 链式落地",
    ...activeRegionGroups,
    ...allNormal
  ];

  const appSelectList = [
    "👋 手动切换",
    "🔗 链式落地",
    ...activeRegionGroups,
    "♻️ 自动选择",
    ...allNormal,
    "DIRECT"
  ];

  config["proxy-groups"] = [
    createTestGroup("DNS", "url-test", allNormal, true),
    createSelectGroup("🌍 总出口", ["👋 手动切换", "🔗 链式落地", "♻️ 自动选择", "🚀 常用节点", ...activeRegionGroups, "DIRECT"]),
    createSelectGroup("👋 手动切换", ["🔗 链式落地", ...allNormal]),
    createSelectGroup("🔗 链式落地", allRelay),
    createSelectGroup("🚀 链式前置", ["♻️ 自动选择", ...activeRegionGroups, ...allNormal, "DIRECT"]),
    createSelectGroup("🚀 常用节点", ["♻️ 自动选择", "🔯 故障转移", "👋 手动切换", "🔗 链式落地", ...activeRegionGroups, "DIRECT"]),
    createTestGroup("♻️ 自动选择", "url-test", allNormal, false),
    createTestGroup("🔯 故障转移", "fallback", allNormal, false),
    createSelectGroup("🎬 视频广告", ["REJECT", "DIRECT"]),
    createSelectGroup("🎥 流媒体", appSelectList),
    createSelectGroup("✈️ Telegram", appSelectList),
    createSelectGroup("🐙 GitHub", appSelectList),
    createTestGroup("🤖 AI 自动", "url-test", finalAiNodes, true),
    createTestGroup("🤖 AI 故障转移", "fallback", finalAiNodes, true),
    createSelectGroup("🤖 智能 AI", aiSelectList),
    ...regionGroupObjects
  ];

  // ================= 6. 防截断规则集（精简为 5 个高频核心规则，含 Telegram 纯 IP 段） =================
  const geositeBase = h + "gh-proxy" + ".com/" + h + "raw.githubusercontent" + ".com/MetaCubeX/meta-rules-dat/meta/geo/geosite/";
  const geoipBase = h + "gh-proxy" + ".com/" + h + "raw.githubusercontent" + ".com/MetaCubeX/meta-rules-dat/meta/geo/geoip/";

  const createMrsProvider = (baseUrl, fileName, behavior) => ({
    type: "http",
    format: "mrs",
    behavior,
    proxy: "🌍 总出口",
    url: baseUrl + fileName + ".mrs",
    path: "./ruleset/" + fileName + ".mrs",
    interval: 86400
  });

  config["rule-providers"] = {
    ADS: createMrsProvider(geositeBase, "category-ads-all", "domain"),
    AI: createMrsProvider(geositeBase, "category-ai-!cn", "domain"),
    STREAM: createMrsProvider(geositeBase, "category-media", "domain"),
    CN_DOMAIN: createMrsProvider(geositeBase, "geolocation-cn", "domain"),
    TELEGRAM_IP: createMrsProvider(geoipBase, "telegram", "ipcidr")
  };

  // ================= 7. 全量接管分流规则（X 合并进流媒体，新增 TG & GitHub，DeepSeek 直连） =================
  config["rules"] = [
    "IP-CIDR,127.0.0.0/8,DIRECT,no-resolve",
    "IP-CIDR,10.0.0.0/8,DIRECT,no-resolve",
    "IP-CIDR,172.16.0.0/12,DIRECT,no-resolve",
    "IP-CIDR,192.168.0.0/16,DIRECT,no-resolve",
    "IP-CIDR6,::1/128,DIRECT,no-resolve",
    "IP-CIDR6,fc00::/7,DIRECT,no-resolve",
    "IP-CIDR6,fe80::/10,DIRECT,no-resolve",
    "DOMAIN-SUFFIX,local,DIRECT",

    // DeepSeek 显式走国内直连
    "DOMAIN-SUFFIX,deepseek.com,DIRECT",

    "RULE-SET,ADS,🎬 视频广告",

    // Telegram 域名 + 纯 IP 段分流
    "GEOSITE,telegram,✈️ Telegram",
    "DOMAIN-SUFFIX,t.me,✈️ Telegram",
    "DOMAIN-SUFFIX,tdesktop.com,✈️ Telegram",
    "DOMAIN-SUFFIX,telegra.ph,✈️ Telegram",
    "DOMAIN-SUFFIX,telegram.me,✈️ Telegram",
    "DOMAIN-SUFFIX,telegram.org,✈️ Telegram",
    "DOMAIN-SUFFIX,telesco.pe,✈️ Telegram",
    "RULE-SET,TELEGRAM_IP,✈️ Telegram,no-resolve",

    // GitHub 独立分流
    "GEOSITE,github,🐙 GitHub",
    "DOMAIN-SUFFIX,github.com,🐙 GitHub",
    "DOMAIN-SUFFIX,githubusercontent.com,🐙 GitHub",
    "DOMAIN-SUFFIX,github.io,🐙 GitHub",
    "DOMAIN-SUFFIX,githubassets.com,🐙 GitHub",
    "DOMAIN-SUFFIX,ghcr.io,🐙 GitHub",

    // 海外 AI 统一归入“🤖 智能 AI”（含 Grok / x.ai）
    "DOMAIN-SUFFIX,x.ai,🤖 智能 AI",
    "DOMAIN-SUFFIX,grok.com,🤖 智能 AI",
    "DOMAIN-SUFFIX,grok" + ".x.com,🤖 智能 AI",

    "DOMAIN-SUFFIX,openai.com,🤖 智能 AI",
    "DOMAIN-SUFFIX,chatgpt.com,🤖 智能 AI",
    "DOMAIN-SUFFIX,oaistatic.com,🤖 智能 AI",
    "DOMAIN-SUFFIX,oaiusercontent.com,🤖 智能 AI",
    "DOMAIN-SUFFIX,auth0" + ".openai.com,🤖 智能 AI",

    "DOMAIN-SUFFIX,anthropic.com,🤖 智能 AI",
    "DOMAIN-SUFFIX,claude.ai,🤖 智能 AI",
    "DOMAIN-SUFFIX,claude.com,🤖 智能 AI",
    "DOMAIN-SUFFIX,claudeusercontent.com,🤖 智能 AI",
    "DOMAIN-SUFFIX,anthropicusercontent.com,🤖 智能 AI",

    "DOMAIN-SUFFIX,gemini" + ".google.com,🤖 智能 AI",
    "DOMAIN-SUFFIX,aistudio" + ".google.com,🤖 智能 AI",
    "DOMAIN-SUFFIX,generativelanguage" + ".googleapis.com,🤖 智能 AI",
    "DOMAIN-SUFFIX,ai" + ".google.dev,🤖 智能 AI",
    "DOMAIN-SUFFIX,makersuite" + ".google.com,🤖 智能 AI",

    "DOMAIN-SUFFIX,copilot" + ".microsoft.com,🤖 智能 AI",
    "DOMAIN-SUFFIX,githubcopilot.com,🤖 智能 AI",
    "DOMAIN-SUFFIX,api" + ".githubcopilot.com,🤖 智能 AI",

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

    "RULE-SET,AI,🤖 智能 AI",

    // 主流海外媒体统一走“🎥 流媒体”（已合并 X/Twitter 与 YouTube）
    "GEOSITE,twitter,🎥 流媒体",
    "DOMAIN-SUFFIX,x.com,🎥 流媒体",
    "DOMAIN-SUFFIX,twitter.com,🎥 流媒体",
    "DOMAIN-SUFFIX,t.co,🎥 流媒体",
    "DOMAIN-SUFFIX,twimg.com,🎥 流媒体",
    "GEOSITE,youtube,🎥 流媒体",
    "RULE-SET,STREAM,🎥 流媒体",

    "DOMAIN-SUFFIX,google.com,🌍 总出口",

    "GEOSITE,cn,DIRECT",
    "RULE-SET,CN_DOMAIN,DIRECT",
    "DOMAIN-SUFFIX,cn,DIRECT",
    "GEOIP,CN,DIRECT,no-resolve",

    "MATCH,🌍 总出口"
  ];

  return config;
};
