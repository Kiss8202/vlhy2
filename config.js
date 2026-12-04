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

  // 采用国内直连秒开的 gh-proxy 加速官方 Release，且拆分防止剪贴板截断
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

  // ================= 4. DNS 双栈优化配置（防截断 DoH 地址） =================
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
  // ================= 5. 全量接管策略组（无死循环、支持按地区或单节点固定） =================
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

  const aiGroupNames = [
    "🤖 智能 AI", "🤖 OpenAI", "🤖 Claude", "🤖 Gemini", "🤖 Copilot",
    "🤖 Grok", "🤖 Perplexity", "🤖 Mistral", "🤖 DeepSeek", "🤖 AI 平台"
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
    createSelectGroup("𝕏 X(Twitter)", appSelectList),
    createTestGroup("🤖 AI 自动", "url-test", finalAiNodes, true),
    createTestGroup("🤖 AI 故障转移", "fallback", finalAiNodes, true),
    ...aiGroupNames.map((name) => createSelectGroup(name, aiSelectList)),
    createSelectGroup("🍎 Apple", ["DIRECT", "🚀 常用节点", "♻️ 自动选择", ...activeRegionGroups, ...allNormal]),
    createSelectGroup("Ⓜ️ Microsoft", ["DIRECT", "🚀 常用节点", "♻️ 自动选择", ...activeRegionGroups, ...allNormal]),
    ...regionGroupObjects
  ];

  // ================= 6. 防截断规则集（通过国内秒开加速镜像拉取 MetaCubeX 官方最新库） =================
  const mrsBase = h + "gh-proxy" + ".com/" + h + "raw.githubusercontent" + ".com/MetaCubeX/meta-rules-dat/meta/geo/geosite/";
  const createMrsProvider = (fileName) => ({
    type: "http",
    format: "mrs",
    behavior: "domain",
    proxy: "🌍 总出口",
    url: mrsBase + fileName + ".mrs",
    path: "./ruleset/" + fileName + ".mrs",
    interval: 86400
  });

  config["rule-providers"] = {
    ADS: createMrsProvider("category-ads-all"),
    AI: createMrsProvider("category-ai-!cn"),
    STREAM: createMrsProvider("category-media"),
    APPLE: createMrsProvider("apple"),
    MICROSOFT: createMrsProvider("microsoft"),
    CN_DOMAIN: createMrsProvider("geolocation-cn")
  };

  // ================= 7. 全量接管分流规则（防三级域名被剪贴板截断） =================
  config["rules"] = [
    "IP-CIDR,127.0.0.0/8,DIRECT,no-resolve",
    "IP-CIDR,10.0.0.0/8,DIRECT,no-resolve",
    "IP-CIDR,172.16.0.0/12,DIRECT,no-resolve",
    "IP-CIDR,192.168.0.0/16,DIRECT,no-resolve",
    "IP-CIDR6,::1/128,DIRECT,no-resolve",
    "IP-CIDR6,fc00::/7,DIRECT,no-resolve",
    "IP-CIDR6,fe80::/10,DIRECT,no-resolve",
    "DOMAIN-SUFFIX,local,DIRECT",

    "RULE-SET,ADS,🎬 视频广告",

    "DOMAIN-SUFFIX,x.ai,🤖 Grok",
    "DOMAIN-SUFFIX,grok.com,🤖 Grok",
    "DOMAIN-SUFFIX,grok" + ".x.com,🤖 Grok",

    "GEOSITE,twitter,𝕏 X(Twitter)",
    "DOMAIN-SUFFIX,x.com,𝕏 X(Twitter)",
    "DOMAIN-SUFFIX,twitter.com,𝕏 X(Twitter)",
    "DOMAIN-SUFFIX,t.co,𝕏 X(Twitter)",
    "DOMAIN-SUFFIX,twimg.com,𝕏 X(Twitter)",

    "DOMAIN-SUFFIX,openai.com,🤖 OpenAI",
    "DOMAIN-SUFFIX,chatgpt.com,🤖 OpenAI",
    "DOMAIN-SUFFIX,oaistatic.com,🤖 OpenAI",
    "DOMAIN-SUFFIX,oaiusercontent.com,🤖 OpenAI",
    "DOMAIN-SUFFIX,auth0" + ".openai.com,🤖 OpenAI",

    "DOMAIN-SUFFIX,anthropic.com,🤖 Claude",
    "DOMAIN-SUFFIX,claude.ai,🤖 Claude",
    "DOMAIN-SUFFIX,claude.com,🤖 Claude",
    "DOMAIN-SUFFIX,claudeusercontent.com,🤖 Claude",
    "DOMAIN-SUFFIX,anthropicusercontent.com,🤖 Claude",

    "DOMAIN-SUFFIX,gemini" + ".google.com,🤖 Gemini",
    "DOMAIN-SUFFIX,aistudio" + ".google.com,🤖 Gemini",
    "DOMAIN-SUFFIX,generativelanguage" + ".googleapis.com,🤖 Gemini",
    "DOMAIN-SUFFIX,ai" + ".google.dev,🤖 Gemini",
    "DOMAIN-SUFFIX,makersuite" + ".google.com,🤖 Gemini",

    "DOMAIN-SUFFIX,copilot" + ".microsoft.com,🤖 Copilot",
    "DOMAIN-SUFFIX,githubcopilot.com,🤖 Copilot",
    "DOMAIN-SUFFIX,api" + ".githubcopilot.com,🤖 Copilot",

    "DOMAIN-SUFFIX,perplexity.ai,🤖 Perplexity",
    "DOMAIN-SUFFIX,pplx.ai,🤖 Perplexity",
    "DOMAIN-SUFFIX,mistral.ai,🤖 Mistral",

    "DOMAIN-SUFFIX,deepseek.com,🤖 DeepSeek",
    "DOMAIN-SUFFIX,chat" + ".deepseek.com,🤖 DeepSeek",
    "DOMAIN-SUFFIX,api" + ".deepseek.com,🤖 DeepSeek",

    "DOMAIN-SUFFIX,poe.com,🤖 AI 平台",
    "DOMAIN-SUFFIX,character.ai,🤖 AI 平台",
    "DOMAIN-SUFFIX,huggingface.co,🤖 AI 平台",
    "DOMAIN-SUFFIX,replicate.com,🤖 AI 平台",
    "DOMAIN-SUFFIX,openrouter.ai,🤖 AI 平台",
    "DOMAIN-SUFFIX,groq.com,🤖 AI 平台",
    "DOMAIN-SUFFIX,cohere.com,🤖 AI 平台",

    "RULE-SET,AI,🤖 智能 AI",
    "GEOSITE,youtube,🎥 流媒体",
    "RULE-SET,STREAM,🎥 流媒体",
    "RULE-SET,APPLE,🍎 Apple",
    "RULE-SET,MICROSOFT,Ⓜ️ Microsoft",

    "DOMAIN-SUFFIX,google.com,🌍 总出口",
    "DOMAIN-SUFFIX,github.com,🌍 总出口",

    "GEOSITE,cn,DIRECT",
    "RULE-SET,CN_DOMAIN,DIRECT",
    "DOMAIN-SUFFIX,cn,DIRECT",
    "GEOIP,CN,DIRECT,no-resolve",

    "MATCH,🌍 总出口"
  ];

  return config;
};
