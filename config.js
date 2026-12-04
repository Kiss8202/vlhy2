const main = (config, profileName) => {
  // ================= 1. 动态读取订阅节点 & 重构“🔗 链式落地”与“🚀 链式前置” =================
  const rawProxies = Array.isArray(config.proxies) ? config.proxies : [];
  const infoKeywords = ["剩余流量", "套餐到期", "距离下次", "官网", "地址", "重置", "过期", "Expire", "Traffic"];

  const validProxies = rawProxies.filter((p) => {
    if (!p || !p.name) return false;
    return !infoKeywords.some((kw) => p.name.includes(kw));
  });

  const relayNodes = [];
  const normalNodes = [];

  validProxies.forEach((p) => {
    // 统一设置出站 IPv4 优先（纯 v6 节点依然自动走 v6）
    p["ip-version"] = "ipv4-first";

    // 纯字符串判断是否为中转落地节点
    if (p.name.includes("链式代理") || p.name.includes("链式落地") || p.name.includes("落地") || p["dialer-proxy"]) {
      let cleanName = p.name;
      if (cleanName.includes("链式代理 - ")) {
        cleanName = cleanName.split("链式代理 - ").pop();
      } else if (cleanName.includes("链式落地 - ")) {
        cleanName = cleanName.split("链式落地 - ").pop();
      } else if (cleanName.includes("落地 - ")) {
        cleanName = cleanName.split("落地 - ").pop();
      }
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

  // 地区关键字匹配（纯数组匹配，100% 稳定兼容）
  const matchKeywords = (name, keywords) => keywords.some((kw) => name.toLowerCase().includes(kw.toLowerCase()));

  const hkKw = ["港", "HK", "Hong Kong", "HongKong"];
  const twKw = ["台", "TW", "Taiwan", "Taipei", "新北", "彰化"];
  const usKw = ["美", "US", "United States", "America", "Los Angeles", "San Jose", "Seattle", "Dallas", "Chicago", "New York", "Silicon", "凤凰城", "圣何塞", "洛杉矶", "西雅图"];
  const deKw = ["德", "DE", "Germany", "Frankfurt", "法兰克福"];
  const jpKw = ["日", "JP", "Japan", "Tokyo", "Osaka", "东京", "大阪"];
  const sgKw = ["新", "SG", "Singapore", "狮城"];

  const hkNodes = allNormal.filter((n) => matchKeywords(n, hkKw));
  const twNodes = allNormal.filter((n) => matchKeywords(n, twKw));
  const usNodes = allNormal.filter((n) => matchKeywords(n, usKw));
  const deNodes = allNormal.filter((n) => matchKeywords(n, deKw));
  const jpNodes = allNormal.filter((n) => matchKeywords(n, jpKw));
  const sgNodes = allNormal.filter((n) => matchKeywords(n, sgKw));

  const allKnownKw = [...hkKw, ...twKw, ...usKw, ...deKw, ...jpKw, ...sgKw];
  const otherNodes = allNormal.filter((n) => !matchKeywords(n, allKnownKw));

  const activeRegionGroups = [];
  const regionGroupObjects = [];

  const registerRegion = (groupName, speedGroupName, nodesList) => {
    if (nodesList.length > 0) {
      activeRegionGroups.push(groupName);
      regionGroupObjects.push({
        name: groupName,
        type: "select",
        proxies: [speedGroupName, ...nodesList],
        "interrupt-exist-connections": false
      });
      regionGroupObjects.push({
        name: speedGroupName,
        type: "url-test",
        proxies: nodesList,
        hidden: true,
        url: "http://gstatic.com",
        interval: 300,
        tolerance: 50,
        "interrupt-exist-connections": false
      });
    }
  };

  registerRegion("🇭🇰 香港节点", "⚡️ 🇭🇰 香港 - 自动测速", hkNodes);
  registerRegion("🇹🇼 台湾节点", "⚡️ 🇹🇼 台湾 - 自动测速", twNodes);
  registerRegion("🇺🇸 美国节点", "⚡️ 🇺🇸 美国 - 自动测速", usNodes);
  registerRegion("🇩🇪 德国节点", "⚡️ 🇩🇪 德国 - 自动测速", deNodes);
  registerRegion("🇯🇵 日本节点", "⚡️ 🇯🇵 日本 - 自动测速", jpNodes);
  registerRegion("🇸🇬 新加坡节点", "⚡️ 🇸🇬 新加坡 - 自动测速", sgNodes);
  registerRegion("🌐 其他地区", "⚡️ 🌐 其他 - 自动测速", otherNodes);

  const aiExcludeKw = [...hkKw, "中", "CN", "回国", "Domestic"];
  const aiNodes = allNormal.filter((n) => !matchKeywords(n, aiExcludeKw));
  const finalAiNodes = aiNodes.length > 0 ? aiNodes : allNormal;

  // ================= 2. 顶层双栈入站 & 出站 IPv4 优先参数 =================
  config["ipv6"] = true;
  config["ip-version"] = "ipv4-first";
  config["tcp-concurrent"] = false;
  config["unified-delay"] = true;

  // 替换为国内可用度更高的 testingcf.jsdelivr.net 节点
  config["geox-url"] = {
    geoip: "https://jsdelivr.net",
    geosite: "https://jsdelivr.net",
    mmdb: "https://jsdelivr.net",
    asn: "https://jsdelivr.net"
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

  // ================= 3. DNS 双栈优化配置 =================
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
    nameserver: [
      "https://8.8.8",
      "https://1.1.1"
    ],
    "nameserver-policy": {
      "geosite:private": ["223.5.5.5", "119.29.29.29"],
      "geosite:cn": ["223.5.5.5", "119.29.29.29"],
      "geosite:geolocation-!cn": [
        "https://8.8.8",
        "https://1.1.1"
      ]
    },
    fallback: [],
    "fallback-filter": {
      geoip: true,
      "geoip-code": "CN",
      ipcidr: ["240.0.0.0/4", "0.0.0.0/32", "127.0.0.0/8", "100.64.0.0/10"]
    }
  };
  // ================= 4. 策略组排序与归拢（👋 手动切换 紧跟 🌍 总出口，中转归拢到 🔗 链式落地 & 🚀 链式前置） =================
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
    {
      name: "DNS",
      type: "url-test",
      proxies: allNormal,
      hidden: true,
      url: "http://gstatic.com",
      interval: 300,
      tolerance: 50,
      "interrupt-exist-connections": false
    },
    {
      name: "🌍 总出口",
      type: "select",
      proxies: ["👋 手动切换", "🔗 链式落地", "♻️ 自动选择", "🚀 常用节点", ...activeRegionGroups, "DIRECT"],
      "interrupt-exist-connections": false
    },
    {
      name: "👋 手动切换",
      type: "select",
      proxies: ["🔗 链式落地", ...allNormal],
      "interrupt-exist-connections": false
    },
    {
      name: "🔗 链式落地",
      type: "select",
      proxies: allRelay,
      "interrupt-exist-connections": false
    },
    {
      name: "🚀 链式前置",
      type: "select",
      proxies: ["♻️ 自动选择", "👋 手动切换", ...activeRegionGroups, ...allNormal, "DIRECT"],
      "interrupt-exist-connections": false
    },
    {
      name: "🚀 常用节点",
      type: "select",
      proxies: ["♻️ 自动选择", "🔯 故障转移", "👋 手动切换", "🔗 链式落地", ...activeRegionGroups, "DIRECT"],
      "interrupt-exist-connections": false
    },
    {
      name: "♻️ 自动选择",
      type: "url-test",
      proxies: allNormal,
      url: "http://gstatic.com",
      interval: 300,
      tolerance: 50,
      "interrupt-exist-connections": false
    },
    {
      name: "🔯 故障转移",
      type: "fallback",
      proxies: allNormal,
      url: "http://gstatic.com",
      interval: 300,
      tolerance: 50,
      "interrupt-exist-connections": false
    },
    {
      name: "🎬 视频广告",
      type: "select",
      proxies: ["REJECT", "DIRECT"],
      "interrupt-exist-connections": false
    },
    {
      name: "🎥 流媒体",
      type: "select",
      proxies: appSelectList,
      "interrupt-exist-connections": false
    },
    {
      name: "𝕏 X(Twitter)",
      type: "select",
      proxies: appSelectList,
      "interrupt-exist-connections": false
    },
    {
      name: "🤖 AI 自动",
      type: "url-test",
      proxies: finalAiNodes,
      hidden: true,
      url: "http://gstatic.com",
      interval: 300,
      tolerance: 50,
      "interrupt-exist-connections": false
    },
    {
      name: "🤖 AI 故障转移",
      type: "fallback",
      proxies: finalAiNodes,
      hidden: true,
      url: "http://gstatic.com",
      interval: 300,
      tolerance: 50,
      "interrupt-exist-connections": false
    },
    { name: "🤖 智能 AI", type: "select", proxies: aiSelectList, "interrupt-exist-connections": false },
    { name: "🤖 OpenAI", type: "select", proxies: aiSelectList, "interrupt-exist-connections": false },
    { name: "🤖 Claude", type: "select", proxies: aiSelectList, "interrupt-exist-connections": false },
    { name: "🤖 Gemini", type: "select", proxies: aiSelectList, "interrupt-exist-connections": false },
    { name: "🤖 Copilot", type: "select", proxies: aiSelectList, "interrupt-exist-connections": false },
    { name: "🤖 Grok", type: "select", proxies: aiSelectList, "interrupt-exist-connections": false },
    { name: "🤖 Perplexity", type: "select", proxies: aiSelectList, "interrupt-exist-connections": false },
    { name: "🤖 Mistral", type: "select", proxies: aiSelectList, "interrupt-exist-connections": false },
    { name: "🤖 DeepSeek", type: "select", proxies: aiSelectList, "interrupt-exist-connections": false },
    { name: "🤖 AI 平台", type: "select", proxies: aiSelectList, "interrupt-exist-connections": false },
    {
      name: "🍎 Apple",
      type: "select",
      proxies: ["DIRECT", "🚀 常用节点", "♻️ 自动选择", ...activeRegionGroups, ...allNormal],
      "interrupt-exist-connections": false
    },
    {
      name: "Ⓜ️ Microsoft",
      type: "select",
      proxies: ["DIRECT", "🚀 常用节点", "♻️ 自动选择", ...activeRegionGroups, ...allNormal],
      "interrupt-exist-connections": false
    },
    ...regionGroupObjects
  ];

  // ================= 5. 全量接管规则集（走代理直连 GitHub 官方源，彻底解决 EOF 报错） =================
  config["rule-providers"] = {
    ADS: {
      type: "http",
      format: "mrs",
      behavior: "domain",
      proxy: "🌍 总出口",
      url: "https://githubusercontent.com",
      path: "./ruleset/ads.mrs",
      interval: 86400
    },
    AI: {
      type: "http",
      format: "mrs",
      behavior: "domain",
      proxy: "🌍 总出口",
      url: "https://githubusercontent.com",
      path: "./ruleset/ai.mrs",
      interval: 86400
    },
    STREAM: {
      type: "http",
      format: "mrs",
      behavior: "domain",
      proxy: "🌍 总出口",
      url: "https://githubusercontent.com",
      path: "./ruleset/stream.mrs",
      interval: 86400
    },
    APPLE: {
      type: "http",
      format: "mrs",
      behavior: "domain",
      proxy: "🌍 总出口",
      url: "https://githubusercontent.com",
      path: "./ruleset/apple.mrs",
      interval: 86400
    },
    MICROSOFT: {
      type: "http",
      format: "mrs",
      behavior: "domain",
      proxy: "🌍 总出口",
      url: "https://githubusercontent.com",
      path: "./ruleset/microsoft.mrs",
      interval: 86400
    },
    CN_DOMAIN: {
      type: "http",
      format: "mrs",
      behavior: "domain",
      proxy: "🌍 总出口",
      url: "https://githubusercontent.com",
      path: "./ruleset/cn-domain.mrs",
      interval: 86400
    }
  };

  // ================= 6. 全量接管分流规则（全客户端通用局域网 IP-CIDR + X/YouTube/AI/国内分流） =================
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
    "DOMAIN-SUFFIX,https://x.com,🤖 Grok",

    "GEOSITE,twitter,𝕏 X(Twitter)",
    "DOMAIN-SUFFIX,x.com,𝕏 X(Twitter)",
    "DOMAIN-SUFFIX,twitter.com,𝕏 X(Twitter)",
    "DOMAIN-SUFFIX,t.co,𝕏 X(Twitter)",
    "DOMAIN-SUFFIX,twimg.com,𝕏 X(Twitter)",

    "DOMAIN-SUFFIX,openai.com,🤖 OpenAI",
    "DOMAIN-SUFFIX,chatgpt.com,🤖 OpenAI",
    "DOMAIN-SUFFIX,oaistatic.com,🤖 OpenAI",
    "DOMAIN-SUFFIX,oaiusercontent.com,🤖 OpenAI",
    "DOMAIN-SUFFIX,https://openai.com,🤖 OpenAI",

    "DOMAIN-SUFFIX,anthropic.com,🤖 Claude",
    "DOMAIN-SUFFIX,claude.ai,🤖 Claude",
    "DOMAIN-SUFFIX,claude.com,🤖 Claude",
    "DOMAIN-SUFFIX,claudeusercontent.com,🤖 Claude",
    "DOMAIN-SUFFIX,anthropicusercontent.com,🤖 Claude",

    "DOMAIN-SUFFIX,https://google.com,🤖 Gemini",
    "DOMAIN-SUFFIX,https://google.com,🤖 Gemini",
    "DOMAIN-SUFFIX,https://googleapis.com,🤖 Gemini",
    "DOMAIN-SUFFIX,ai.google.dev,🤖 Gemini",
    "DOMAIN-SUFFIX,https://google.com,🤖 Gemini",

    "DOMAIN-SUFFIX,https://microsoft.com,🤖 Copilot",
    "DOMAIN-SUFFIX,githubcopilot.com,🤖 Copilot",
    "DOMAIN-SUFFIX,https://githubcopilot.com,🤖 Copilot",

    "DOMAIN-SUFFIX,perplexity.ai,🤖 Perplexity",
    "DOMAIN-SUFFIX,pplx.ai,🤖 Perplexity",
    "DOMAIN-SUFFIX,mistral.ai,🤖 Mistral",

    "DOMAIN-SUFFIX,deepseek.com,🤖 DeepSeek",
    "DOMAIN-SUFFIX,https://deepseek.com,🤖 DeepSeek",
    "DOMAIN-SUFFIX,https://deepseek.com,🤖 DeepSeek",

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
