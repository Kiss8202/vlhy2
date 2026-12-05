const main = (config, profileName) => {
  // ================= 0. 快捷自定义区（随时在此增删域名，无需改动下方代码） =================
  const customDirectList = [
  "deepseek.com",

  // 大陆抖音核心与视频分发域名
  "douyin.com",
  "douyincdn.com",
  "douyinpic.com",
  "douyinstatic.com",
  "douyinvod.com",
  "iesdouyin.com",
  "amemv.com",

  // 红果免费短剧/漫剧（番茄系）核心与静态资源域名
  "hongguoduanju.com",
  "hongguomj.com",
  "fqnovel.com",
  "fqnovelstatic.com",
  "changdunovel.com",
  "novelfm.com",

  // 字节跳动国内通用图片/API/静态组件域名
  "snssdk.com",
  "bytedance.com",
  "byteimg.com",
  "bytegecko.com",
  "zijieapi.com",

  // ── 以下为补充项 ──

  // 火山引擎：抖音大量 API 与 CDN 实际走这里，缺失可能导致视频加载慢或接口超时
  "volces.com",
  "volcengine.com",
  "volcsirius.com",

  // 字节其他核心产品与通用基础设施
  "bytedance.net",
  "toutiao.com",
  "pstatp.com",        // 头条/抖音系常用静态资源与 CDN
  "ixigua.com",        // 西瓜视频
  "dongchedi.com",     // 懂车帝

  // 穿山甲广告联盟 / 抖音系常见追踪与广告 SDK 域名
  "pangolin-sdk-toutiao-b.com",
  "pglstatp-toutiao.com",

  // 字节短链与电商相关（按需保留，若只刷视频不影响，可删）
  "bdurl.net",
  "byteurl.cn",
  "ecombdapi.com",

  // 飞书（若不需要办公场景可删）
  "feishu.cn"
];

  // 强制走代理的域名（已移除 google.com 防止截胡 Gemini；保留主流 IP 检测站防误判直连）
  const customProxyList = [
  // 这里添加域名  
  ];

  // ================= 1. 动态读取订阅节点、开启 UDP、协议美化 & 重构“🔗 链式落地”与“🚀 链式前置” =================
  const rawProxies = Array.isArray(config.proxies) ? config.proxies : [];
  const invalidKeywords = [
    "剩余流量", "套餐到期", "距离下次", "官网", "地址", "重置", "过期",
    "Expire", "Traffic", "维护", "故障", "下线", "测试"
  ];

  const validProxies = rawProxies.filter(
    (p) => p && p.name && !invalidKeywords.some((kw) => p.name.includes(kw))
  );

  const tagProtocol = (proxy) => {
    const typeMap = {
      vless: "VLESS",
      vmess: "VMess",
      trojan: "Trojan",
      ss: "SS",
      ssr: "SSR",
      hysteria2: "HY2",
      hysteria: "HY",
      tuic: "TUIC",
      anytls: "AnyTLS",
      wireguard: "WG"
    };
    const tag = typeMap[(proxy.type || "").toLowerCase()];
    if (!tag) return proxy.name;
    if (proxy.name.toLowerCase().includes(tag.toLowerCase())) return proxy.name;
    return "[" + tag + "] " + proxy.name;
  };

  const relayNodes = [];
  const normalNodes = [];

  validProxies.forEach((p) => {
    p["ip-version"] = "ipv4-first";
    p["udp"] = true;

    if (p.name.includes("链式代理") || p.name.includes("链式落地") || p.name.includes("落地") || p["dialer-proxy"]) {
      let cleanName = p.name;
      ["链式代理 - ", "链式落地 - ", "落地 - "].forEach((prefix) => {
        if (cleanName.includes(prefix)) cleanName = cleanName.split(prefix).pop();
      });
      if (cleanName.startsWith("手动节点 - ")) {
        cleanName = cleanName.replace("手动节点 - ", "");
      }
      p.name = cleanName.trim();
      p.name = "🔗 链式落地 - " + tagProtocol(p);
      p["dialer-proxy"] = "🚀 链式前置";
      relayNodes.push(p.name);
    } else {
      p.name = tagProtocol(p);
      normalNodes.push(p.name);
    }
  });

  config.proxies = validProxies;

  const allNormal = normalNodes.length > 0 ? normalNodes : ["DIRECT"];
  const allRelay = relayNodes.length > 0 ? relayNodes : allNormal;

  // ================= 2. 国家/地区动态识别与专属测速组工厂 =================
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

  // 防剪贴板吞链接：拆分协议头与多级域名
  const h = "https:/" + "/";
  const generalTestUrl = "http:/" + "/www.gstatic" + ".com/generate_204";
  const aiTestUrl = h + "cp.cloudflare" + ".com/generate_204";

  const createSelectGroup = (name, proxies) => ({
    name,
    type: "select",
    proxies,
    "interrupt-exist-connections": false
  });

  const createTestGroup = (name, type, proxies, hidden = false, customUrl = generalTestUrl) => ({
    name,
    type,
    proxies,
    hidden,
    url: customUrl,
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

  // ================= 3. 顶层双栈入站、出站 IPv4 优先、TCP 并发 & 标准 TUN 接管 =================
  config["mode"] = "rule";
  config["log-level"] = "info";
  config["external-controller"] = "127.0.0.1:9090";
  config["ipv6"] = true;
  config["ip-version"] = "ipv4-first";
  config["tcp-concurrent"] = true;
  config["unified-delay"] = true;

  config["profile"] = {
    "store-selected": true,
    "store-fake-ip": true
  };

  // 新增：标准化 TUN 虚拟网卡配置，保障手机端（鸿蒙/安卓）导出通用性与 DNS 完整劫持
if (!config.tun) config.tun = {};
config.tun.stack = "mixed";
config.tun["auto-route"] = true;
config.tun["auto-detect-interface"] = true;
config.tun["dns-hijack"] = ["any:53", "tcp://any:53"];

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
  "override-destination": false,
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
      "+.googleapis.com": [dnsGoogle, dnsCloudflare],
      "+.gstatic.com": [dnsGoogle, dnsCloudflare],
      "geosite:geolocation-!cn": [dnsGoogle, dnsCloudflare],
      "geosite:cn": ["223.5.5.5", "119.29.29.29"]
    }
  };
  // ================= 5. 全量接管策略组 =================
  const aiSelectList = [
    "🤖 AI 自动",
    "🤖 AI 故障转移",
    "👋 手动切换",
    "🔗 链式落地",
    ...activeRegionGroups,
    ...allNormal
  ];

  const appSelectList = [
    "♻️ 自动选择",
    "👋 手动切换",
    "🔗 链式落地",
    ...activeRegionGroups,
    ...allNormal,
    "DIRECT"
  ];

  config["proxy-groups"] = [
    createTestGroup("DNS", "url-test", allNormal, true),
    createSelectGroup("🌍 总出口", ["♻️ 自动选择", "👋 手动切换", "🔗 链式落地", ...activeRegionGroups, "DIRECT"]),
    createSelectGroup("👋 手动切换", ["🔗 链式落地", ...allNormal]),
    createSelectGroup("🔗 链式落地", allRelay),
    createSelectGroup("🚀 链式前置", ["♻️ 自动选择", ...activeRegionGroups, ...normalNodes, "DIRECT"]),
    createTestGroup("♻️ 自动选择", "url-test", allNormal, false),
    createTestGroup("🔯 故障转移", "fallback", allNormal, false),
    createSelectGroup("🎬 视频广告", ["REJECT", "DIRECT"]),
    createSelectGroup("🎥 流媒体", appSelectList),
    createSelectGroup("✈️ Telegram", appSelectList),
    createSelectGroup("🐙 GitHub", appSelectList),
    createTestGroup("🤖 AI 自动", "url-test", finalAiNodes, true, aiTestUrl),
    createTestGroup("🤖 AI 故障转移", "fallback", finalAiNodes, true, aiTestUrl),
    createSelectGroup("🤖 智能 AI", aiSelectList),
    createSelectGroup("🐟 漏网之鱼", ["🌍 总出口", "♻️ 自动选择", "👋 手动切换", "🔗 链式落地", ...activeRegionGroups, "DIRECT"]),
    ...regionGroupObjects
  ];

  // ================= 6. 防截断规则集 =================
  const geositeBase = h + "gh-proxy" + ".com/" + h + "raw.githubusercontent" + ".com/MetaCubeX/meta-rules-dat/meta/geo/geosite/";
  const geoipBase = h + "gh-proxy" + ".com/" + h + "raw.githubusercontent" + ".com/MetaCubeX/meta-rules-dat/meta/geo/geoip/";

  const createMrsProvider = (baseUrl, fileName, behavior) => ({
    type: "http",
    format: "mrs",
    behavior,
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

  // ================= 7. 全量接管分流规则（已校准 AI 优先、X App 秒开与全端通用顺序） =================
  config["rules"] = [
    // 1. 本地局域网与保留地址直连
    "IP-CIDR,127.0.0.0/8,DIRECT,no-resolve",
    "IP-CIDR,10.0.0.0/8,DIRECT,no-resolve",
    "IP-CIDR,172.16.0.0/12,DIRECT,no-resolve",
    "IP-CIDR,192.168.0.0/16,DIRECT,no-resolve",
    "IP-CIDR6,::1/128,DIRECT,no-resolve",
    "IP-CIDR6,fc00::/7,DIRECT,no-resolve",
    "IP-CIDR6,fe80::/10,DIRECT,no-resolve",
    "DOMAIN-SUFFIX,local,DIRECT",

    // 2. 顶部快捷自定义黑白名单最高优先级匹配
    ...customDirectList.map((domain) => "DOMAIN-SUFFIX," + domain + ",DIRECT"),
    ...customProxyList.map((domain) => "DOMAIN-SUFFIX," + domain + ",🌍 总出口"),

    // 3. 海外 AI 统一归入“🤖 智能 AI”（位于流媒体之前，防止 Gemini 被宽泛谷歌域名截胡）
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

    // 4. 主流海外媒体统一走“🎥 流媒体”（置于广告拦截之前，彻底解决 X App 启动卡顿与硬编码 IP 分裂）
    "GEOSITE,twitter,🎥 流媒体",
    "DOMAIN-SUFFIX,x.com,🎥 流媒体",
    "DOMAIN-SUFFIX,twitter.com,🎥 流媒体",
    "DOMAIN-SUFFIX,t.co,🎥 流媒体",
    "DOMAIN-SUFFIX,twimg.com,🎥 流媒体",
    "DOMAIN-SUFFIX,twitpic.com,🎥 流媒体",
    "DOMAIN-SUFFIX,periscope.tv,🎥 流媒体",
    "DOMAIN-SUFFIX,pscp.tv,🎥 流媒体",
    "DOMAIN-SUFFIX,vine.co,🎥 流媒体",
    "IP-ASN,13414,🎥 流媒体,no-resolve",

    "GEOSITE,youtube,🎥 流媒体",
    "DOMAIN-SUFFIX,youtube.com,🎥 流媒体",
    "DOMAIN-SUFFIX,youtu.be,🎥 流媒体",
    "DOMAIN-SUFFIX,googlevideo.com,🎥 流媒体",
    "DOMAIN-SUFFIX,ytimg.com,🎥 流媒体",
    "DOMAIN-SUFFIX,ggpht.com,🎥 流媒体",
    "DOMAIN-SUFFIX,googleapis.com,🎥 流媒体",
    "DOMAIN-SUFFIX,gstatic.com,🎥 流媒体",
    "RULE-SET,STREAM,🎥 流媒体",

    // 5. 广告拦截（放在 AI 与主流媒体之后，既拦截网页广告又不拖慢原生 App 启动）
    "RULE-SET,ADS,🎬 视频广告",

    // 6. Telegram 域名 + 纯 IP 段分流
    "GEOSITE,telegram,✈️ Telegram",
    "DOMAIN-SUFFIX,t.me,✈️ Telegram",
    "DOMAIN-SUFFIX,tdesktop.com,✈️ Telegram",
    "DOMAIN-SUFFIX,telegra.ph,✈️ Telegram",
    "DOMAIN-SUFFIX,telegram.me,✈️ Telegram",
    "DOMAIN-SUFFIX,telegram.org,✈️ Telegram",
    "DOMAIN-SUFFIX,telesco.pe,✈️ Telegram",
    "RULE-SET,TELEGRAM_IP,✈️ Telegram,no-resolve",

    // 7. GitHub 独立分流
    "GEOSITE,github,🐙 GitHub",
    "DOMAIN-SUFFIX,github.com,🐙 GitHub",
    "DOMAIN-SUFFIX,githubusercontent.com,🐙 GitHub",
    "DOMAIN-SUFFIX,github.io,🐙 GitHub",
    "DOMAIN-SUFFIX,githubassets.com,🐙 GitHub",
    "DOMAIN-SUFFIX,ghcr.io,🐙 GitHub",

    // 8. 国内域名与国内 IP 兜底直连
    "GEOSITE,cn,DIRECT",
    "RULE-SET,CN_DOMAIN,DIRECT",
    "DOMAIN-SUFFIX,cn,DIRECT",
    "GEOIP,CN,DIRECT,no-resolve",

    // 9. 未知流量走“🐟 漏网之鱼”（默认跟随“🌍 总出口”）
    "MATCH,🐟 漏网之鱼"
  ];

  return config;
};
