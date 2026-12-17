const main = (config, profileName) => {
  // ================= 0. 快捷自定义区：自定义直连 / 自定义代理 =================
const customDirectList = [
  // 国内常用服务兜底直连（规则集漏网时用）
  "deepseek.com",
  // 腾讯 / 微信
  "qq.com", "qpic.cn", "qlogo.cn",
  "gtimg.com", "servicewechat.com", "tenpay.com",
  // 阿里 / 淘宝
  "taobao.com", "tmall.com", "alicdn.com", "aliyun.com",
  // 京东
  "jd.com", "360buyimg.com", "jdstatic.com",
  // B 站
  "bilibili.com", "bilivideo.com", "bilivideo.cn", "b23.tv",
  // 抖音 / 字节核心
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

  // ================= 1. 节点清洗 =================
  const rawProxies = Array.isArray(config.proxies) ? config.proxies : [];
  const invalidKeywords = [
    "剩余流量","套餐到期","距离下次","官网","地址","重置","过期",
    "Expire","Traffic","维护","故障","下线","测试"
  ];
  const validProxies = rawProxies.filter(
    (p) => p && p.name && !invalidKeywords.some((kw) => p.name.includes(kw))
  );

  const tagProtocol = (p) => p.type ? `${p.name} [${p.type}]` : p.name;

  const relayNodes = [], normalNodes = [];
  const usedNames = new Set();
const makeUnique = (n) => {
  if (!usedNames.has(n)) { usedNames.add(n); return n; }
  let i = 2;
  while (usedNames.has(n + " #" + i)) i++;
  const final = n + " #" + i;
  usedNames.add(final);
  return final;
};
  validProxies.forEach((p) => {
    p["ip-version"] = "ipv4-first";   // 兼容 IPv6-only 机场域名
    p["udp"] = true;
    if (p.name.includes("链式代理") || p.name.includes("链式落地") || p["dialer-proxy"]) {
      let cleanName = p.name;
      ["链式代理 - ","链式落地 - ","落地 - "].forEach((pre) => {
        if (cleanName.includes(pre)) cleanName = cleanName.split(pre).pop();
      });
      cleanName = cleanName.replace("手动节点 - ", "");
      p.name = makeUnique("🔗 链式落地 - " + tagProtocol({ ...p, name: cleanName.trim() }));
      p["dialer-proxy"] = "🚀 链式前置";
      relayNodes.push(p.name);
    } else {
      p.name = makeUnique(tagProtocol(p));
      normalNodes.push(p.name);
    }
  });
  config.proxies = validProxies;

  const allNormal = normalNodes.length ? normalNodes : ["DIRECT"];
  const allRelay  = relayNodes.length ? relayNodes : allNormal;
  const hasRelay = relayNodes.length > 0;

  // ================= 2. 地区分组 =================
  const matchKeywords = (name, kws) => kws.some((k) => {
  const lower = k.toLowerCase();
  const boundary = { us:"us(?:a)?", de:"de(?:u)?", hk:"hk", tw:"tw", jp:"jp", sg:"sg", ru:"ru(?:s)?", cn:"cn(?!2)", isp:"isp" }[lower];
if (boundary) return new RegExp("(^|[^a-z])" + boundary + "($|[^a-z])", "i").test(name);
  return name.toLowerCase().includes(lower);
});
  // 地区关键词统一用"整词"，避免单字 includes() 造成的跨组误命中（如"精美东京"含"美"误入美国组）
  const regions = [
    { group:"🇭🇰 香港节点", speed:"⚡️ 🇭🇰 香港 - 自动测速", kw:["香港","HK","Hong Kong","HongKong"] },
    { group:"🇹🇼 台湾节点", speed:"⚡️ 🇹🇼 台湾 - 自动测速", kw:["台湾","TW","Taiwan","Taipei","新北","彰化"] },
    { group:"🇺🇸 美国节点", speed:"⚡️ 🇺🇸 美国 - 自动测速", kw:["美国","US","United States","America","Los Angeles","San Jose","Seattle","Dallas","Chicago","New York","Silicon","凤凰城","圣何塞","洛杉矶","西雅图"] },
    { group:"🇩🇪 德国节点", speed:"⚡️ 🇩🇪 德国 - 自动测速", kw:["德国","DE","Germany","Frankfurt","法兰克福"] },
    { group:"🇯🇵 日本节点", speed:"⚡️ 🇯🇵 日本 - 自动测速", kw:["日本","JP","Japan","Tokyo","Osaka","东京","大阪"] },
    { group:"🇸🇬 新加坡节点", speed:"⚡️ 🇸🇬 新加坡 - 自动测速", kw:["新加坡","SG","Singapore","狮城"] }
  ];

  const h = "https:/" + "/";
  const generalTestUrl = "http:/" + "/www.gstatic" + ".com/generate_204";
  const aiTestUrl = h + "ios.chat.openai" + ".com/public-api/mobile/server_status/v1";

  const createSelectGroup = (name, proxies) => ({
    name, type:"select", proxies, "interrupt-exist-connections": false
  });
  // 测速间隔拉长到 900s，显著降低后台耗电
  const createTestGroup = (name, type, proxies, hidden = false, customUrl = generalTestUrl, extra = {}) => ({
  name, type, proxies, hidden, url: customUrl,
  interval: 900, ...(type === "url-test" ? { tolerance: 50 } : {}), "interrupt-exist-connections": false,
  ...extra
});

  const activeRegionGroups = [], regionGroupObjects = [], allKnownKw = [];
  regions.forEach(({ group, speed, kw }) => {
    allKnownKw.push(...kw);
    const matched = allNormal.filter((n) => matchKeywords(n, kw));
    if (matched.length) {
      activeRegionGroups.push(group);
      regionGroupObjects.push(createSelectGroup(group, [speed, ...matched]));
      regionGroupObjects.push(createTestGroup(speed, "url-test", matched, true));
    }
  });
  const otherNodes = allNormal.filter((n) => !matchKeywords(n, allKnownKw));
  if (otherNodes.length) {
    activeRegionGroups.push("🌐 其他地区");
    regionGroupObjects.push(createSelectGroup("🌐 其他地区", ["⚡️ 🌐 其他 - 自动测速", ...otherNodes]));
    regionGroupObjects.push(createTestGroup("⚡️ 🌐 其他 - 自动测速", "url-test", otherNodes, true));
  }

  // AI 排除：港/中/回国/俄 等不受支持地区（整词，避免单字误匹配）
const aiExcludeKw = ["香港","HK","Hong Kong","HongKong","China","CN","回国","Domestic","俄罗斯","RU","Russia"];

// AI IP 类型分层：家宽/住宅 > 原生/ISP > 其他（广播/机房/未标注）
const residentialKw = ["家宽","住宅","Residential","家庭","家宽IP"];
const nativeKw = ["原生","原生IP","ISP"];

// 地区 AI 友好度排序（同层内的次级排序，仅影响展示顺序，选路仍按延迟）
const aiPriorityOrder = [
  ["美国","US","United States","America","Los Angeles","San Jose","Seattle","Dallas","Chicago","New York","Silicon","凤凰城","圣何塞","洛杉矶","西雅图"],
  ["日本","JP","Japan","Tokyo","Osaka","东京","大阪"],
  ["新加坡","SG","Singapore","狮城"],
  ["台湾","TW","Taiwan","Taipei","新北","彰化"],
  ["德国","DE","Germany","Frankfurt","法兰克福"]
];
const getAiRank = (name) => {
  const idx = aiPriorityOrder.findIndex((kws) => matchKeywords(name, kws));
  return idx === -1 ? 99 : idx;
};
const byRegion = (arr) => [...arr].sort((a, b) => getAiRank(a) - getAiRank(b));

// ★ 台湾豁免：含 台湾/TW/Taiwan 的节点不因 "CN"/"China" 被误排除
// （防止机场写 "中国台湾" 之类命名把可用 AI 节点误杀）
const taiwanKw = ["台湾","TW","Taiwan","Taipei"];
const aiCandidateNodes = allNormal.filter((n) => {
  if (matchKeywords(n, taiwanKw)) return true;
  return !matchKeywords(n, aiExcludeKw);
});
// 兜底说明：全港/俄等极端订阅下无 AI 可用节点，回退全部节点只为保证有出口（AI 服务仍可能报地区不支持），属已知取舍
const aiPool = aiCandidateNodes.length ? aiCandidateNodes : allNormal;

// AI 三层"互斥"过滤：家宽 / 原生 / 其他，三层互不重叠。
// 目的：fallback 降级到下一层时，下一层绝不含上一层已判不稳定的节点，
// 避免"降级"后又重新选中同一个抖动的家宽节点反复重试。
const aiTier1 = byRegion(aiPool.filter((n) => matchKeywords(n, residentialKw)));
const aiTier2 = byRegion(aiPool.filter((n) => !matchKeywords(n, residentialKw) && matchKeywords(n, nativeKw)));
const aiTier3 = byRegion(aiPool.filter((n) => !matchKeywords(n, residentialKw) && !matchKeywords(n, nativeKw)));

// 分层隐藏测速组 + 故障转移降级链：家宽全挂 → 原生 → 其他
const aiTiers = [
  { name: "🤖 AI-家宽", nodes: aiTier1 },
  { name: "🤖 AI-原生", nodes: aiTier2 },
  { name: "🤖 AI-其他", nodes: aiTier3 }
].filter((t) => t.nodes.length); // 订阅里没有的层直接跳过
// expected-status 收紧为 200-299：OpenAI 对受限地区常见 403/451，3xx/4xx 一律判失败
const aiTierGroups = aiTiers.map((t) =>
  createTestGroup(t.name, "url-test", t.nodes, true, aiTestUrl, { "expected-status": "200-299", "max-failed-times": 5 }));
const aiCascadeName = "🤖 AI 自动降级";
const aiCascadeGroup = createTestGroup(aiCascadeName, "fallback", aiTiers.map((t) => t.name), true, aiTestUrl, { "expected-status": "200-299", "max-failed-times": 5 });

  // ================= 3. 全局：低开销优先 =================
  config["mode"] = "rule";
  config["log-level"] = "warning";          // info 级日志刷盘也耗电
  config["ipv6"] = true;                    // 需要 IPv6，保留开启
config["ip-version"] = "ipv4-first";      // v4 优先，失败再用 v6
  config["tcp-concurrent"] = false;         // ★ 关掉并发握手，省电省 NAT
  config["unified-delay"] = true;
  config["find-process-mode"] = "off";      // ★ Android 发热大头，必关
  config["global-client-fingerprint"] = "chrome";
  // external-controller 交给 App 注入，不要硬写
  const ec = config["external-controller"] || "";
if (!ec || ec.startsWith("0.0.0.0") || ec.startsWith(":")) {
  config["external-controller"] = "127.0.0.1:9090";
}

  config["profile"] = Object.assign({}, config.profile, {
  "store-selected": true,
  "store-fake-ip": true
});

  config["tun"] = Object.assign({}, config.tun, {
    enable: true,
    stack: "mixed",                        // TCP 系统栈 + UDP gvisor，兼容性更好
    mtu: 1500,                              // ★ 补上 MTU
    "auto-route": true,
    "auto-detect-interface": true,
    "strict-route": true,
    "dns-hijack": ["any:53", "tcp://any:53"]
  });

  // 地理库：jsdelivr 单源 + 自动更新（如失效可换 testingcf.jsdelivr.net 等备用镜像）
  const geoxBase = "https:/" + "/fastly.jsdelivr.net/gh/MetaCubeX/meta-rules-dat@release/";
  config["geox-url"] = {
    geoip: geoxBase + "geoip.dat",
    geosite: geoxBase + "geosite.dat",
    mmdb: geoxBase + "country.mmdb",
    asn: geoxBase + "GeoLite2-ASN.mmdb"
  };
  config["geo-auto-update"] = true;
  config["geo-update-interval"] = 168;

  // ★ 嗅探瘦身：关 QUIC 嗅探、关强制 DNS 映射，直连域名直接跳过
  config["sniffer"] = {
    enable: true,
    "force-dns-mapping": false,
    "parse-pure-ip": true,
    "override-destination": false,
    sniff: {
      TLS: { ports: [443, 8443] },
      HTTP: { ports: [80, "8080-8880"], "override-destination": false }
    },
    "skip-domain": [
      "+.push.apple.com",
      "+.mijia.iot.mi.com",
      ...customDirectList.map((d) => "+." + d)
    ]
  };

  // ================= 4. DNS =================
  // 说明：DoH URL 末尾的 "#DNS" 是 Mihomo 的真实语法，表示这个 DoH 查询
// 通过名为 "DNS" 的策略组发起（不是注释）。下方 proxy-groups 里
// createTestGroup("DNS", ...) 这个隐藏组正在被 DoH 真正引用，**不能删**，
// 删了会报 "proxy [DNS] not found" 或回退到 DIRECT，污染防护失效。
  const dnsGoogle = h + "8.8.8.8" + "/dns-query#DNS";
  const dnsCloudflare = h + "1.1.1.1" + "/dns-query#DNS";
  const cnDns = ["223.5.5.5", "119.29.29.29"];
  const dohDns = [
  "https://223.5.5.5/dns-query",
  "https://1.12.12.12/dns-query",
  "223.5.5.5"
];
  config["dns"] = {
  enable: true,
  ipv6: true,
  "enhanced-mode": "fake-ip",
    "fake-ip-range": "198.18.0.1/16",
    "fake-ip-filter-mode": "blacklist",
    "fake-ip-filter": [
      "geosite:private", "geosite:category-ntp",
      "*.lan", "*.local", "localhost", "*.arpa", "*.cn",
      "geosite:cn",
      ...customDirectList.map((d) => "+." + d)
    ],
    "use-hosts": true,
    "use-system-hosts": true,
    "respect-rules": true,
    "default-nameserver": cnDns,
    "proxy-server-nameserver": dohDns,
    "direct-nameserver": cnDns,
    "direct-nameserver-follow-policy": true,
    nameserver: [dnsGoogle, dnsCloudflare],
        "nameserver-policy": {
  "geosite:private": cnDns,
  "geosite:cn": cnDns,
  ...Object.fromEntries(customDirectList.map((d) => ["+." + d, cnDns])),
  ...Object.fromEntries(customProxyList.map((d) => ["+." + d, [dnsGoogle, dnsCloudflare]])),
  "+.googleapis.com": [dnsGoogle, dnsCloudflare],
  "+.gstatic.com": [dnsGoogle, dnsCloudflare]
}
  };

    // ================= 5. 策略组 =================
  const aiRegionGroups = activeRegionGroups.filter((g) => !g.includes("香港"));
  const relayEntry = hasRelay ? ["🔗 链式落地"] : [];
  const aiSelectList = [
  aiCascadeName,
  "👋 手动切换",
  ...relayEntry,
  ...aiRegionGroups,
  ...(aiCandidateNodes.length ? aiCandidateNodes : allNormal)
];
  const appSelectList = [
  "♻️ 自动选择","👋 手动切换", ...relayEntry,
  ...activeRegionGroups, ...allNormal, "DIRECT"
];

// ★ 仅在订阅里确实有链式节点时才创建链式相关组，避免无链式时面板出现空壳组
  const relayGroups = hasRelay ? [
  createSelectGroup("🔗 链式落地", allRelay),
  createSelectGroup("🚀 链式前置", ["♻️ 自动选择", ...activeRegionGroups, ...normalNodes, "DIRECT"])
] : [];

  config["proxy-groups"] = [
  createTestGroup("DNS", "url-test", allNormal, true),
  createSelectGroup("🌍 总出口", ["♻️ 自动选择","🔯 故障转移","👋 手动切换", ...relayEntry, ...activeRegionGroups, "DIRECT"]),
  createSelectGroup("👋 手动切换", [...relayEntry, ...allNormal]),
  ...relayGroups,
  createTestGroup("♻️ 自动选择", "url-test", allNormal, false),
  createTestGroup("🔯 故障转移", "fallback", allNormal, false),
    // ★ 默认 DIRECT：避免广告 SDK 被拒后无限重试导致红果/番茄卡死
    createSelectGroup("🎬 视频广告", ["DIRECT", "REJECT"]),
    createSelectGroup("🎥 流媒体", appSelectList),
    createSelectGroup("✈️ Telegram", appSelectList),
    createSelectGroup("🐙 GitHub", appSelectList),
    ...aiTierGroups,
    aiCascadeGroup,
    createSelectGroup("🤖 智能 AI", aiSelectList),
    createSelectGroup("🐟 漏网之鱼", ["🌍 总出口","♻️ 自动选择","🔯 故障转移","👋 手动切换", ...relayEntry, ...activeRegionGroups, "DIRECT"]),
    ...regionGroupObjects
  ];

  // ================= 6. 规则集 =================
  const geositeBase = "https:/" + "/fastly.jsdelivr.net/gh/MetaCubeX/meta-rules-dat@meta/geo/geosite/";
  const geoipBase   = "https:/" + "/fastly.jsdelivr.net/gh/MetaCubeX/meta-rules-dat@meta/geo/geoip/";
  const mrs = (base, file, behavior) => ({
    type:"http", format:"mrs", behavior,
    url: base + file + ".mrs", path: "./ruleset/" + file + ".mrs", interval: 86400
  });
  config["rule-providers"] = {
    ADS: mrs(geositeBase, "category-ads-all", "domain"),
    AI: mrs(geositeBase, "category-ai-!cn", "domain"),
    STREAM: mrs(geositeBase, "category-media", "domain"),
    TELEGRAM_IP: mrs(geoipBase, "telegram", "ipcidr"),
    CN_IP: mrs(geoipBase, "cn", "ipcidr")     // ★ 兜底：geoip 库挂了也能直连
  };

  // ================= 7. 规则 =================
  config["rules"] = [
  "IP-CIDR,127.0.0.0/8,DIRECT,no-resolve",
  "IP-CIDR,10.0.0.0/8,DIRECT,no-resolve",
  "IP-CIDR,172.16.0.0/12,DIRECT,no-resolve",
  "IP-CIDR,192.168.0.0/16,DIRECT,no-resolve",
  "IP-CIDR,100.64.0.0/10,DIRECT,no-resolve",
  "IP-CIDR6,::1/128,DIRECT,no-resolve",
  "IP-CIDR6,fc00::/7,DIRECT,no-resolve",
  "IP-CIDR6,fe80::/10,DIRECT,no-resolve",
  "DOMAIN-SUFFIX,local,DIRECT",

  ...customDirectList.map((d) => "DOMAIN-SUFFIX," + d + ",DIRECT"),
  ...customProxyList.map((d) => "DOMAIN-SUFFIX," + d + ",🌍 总出口"),
// ★ 国内广告域名也被 ADS 组吃走（默认 DIRECT），避免落到 GEOSITE,cn → DIRECT
//   语义一样但组归属更清晰，便于后续切 REJECT 时排查
  "RULE-SET,ADS,🎬 视频广告",
// ★★★ 方案 B：国内域名直连提前，抖音/网易/微博等不再被 STREAM 截胡 ★★★

  "GEOSITE,cn,DIRECT",
  "DOMAIN-SUFFIX,cn,DIRECT",
  "RULE-SET,CN_IP,DIRECT,no-resolve",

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
  "DOMAIN-SUFFIX,gemini" + ".google.com,🤖 智能 AI",
  "DOMAIN-SUFFIX,aistudio" + ".google.com,🤖 智能 AI",
  "DOMAIN-SUFFIX,generativelanguage" + ".googleapis.com,🤖 智能 AI",
  "DOMAIN-SUFFIX,ai" + ".google.dev,🤖 智能 AI",
  "DOMAIN-SUFFIX,makersuite" + ".google.com,🤖 智能 AI",
  "DOMAIN-SUFFIX,copilot" + ".microsoft.com,🤖 智能 AI",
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
  "DOMAIN-SUFFIX,anthropicusercontent.com,🤖 智能 AI",
  "DOMAIN-SUFFIX,notebooklm.google.com,🤖 智能 AI",
  "DOMAIN-SUFFIX,cursor.com,🤖 智能 AI",
  "DOMAIN-SUFFIX,cursor.sh,🤖 智能 AI",
  "DOMAIN-SUFFIX,codeium.com,🤖 智能 AI",
  "RULE-SET,AI,🤖 智能 AI",

  "GEOSITE,twitter,🎥 流媒体",
  "DOMAIN-SUFFIX,x.com,🎥 流媒体",
  "DOMAIN-SUFFIX,twitter.com,🎥 流媒体",
  "DOMAIN-SUFFIX,t.co,🎥 流媒体",
  "DOMAIN-SUFFIX,twimg.com,🎥 流媒体",
  "DOMAIN-SUFFIX,pscp.tv,🎥 流媒体",

  "GEOSITE,youtube,🎥 流媒体",
  "DOMAIN-SUFFIX,youtube.com,🎥 流媒体",
  "DOMAIN-SUFFIX,youtu.be,🎥 流媒体",
  "DOMAIN-SUFFIX,googlevideo.com,🎥 流媒体",
  "DOMAIN-SUFFIX,ytimg.com,🎥 流媒体",
  "DOMAIN-SUFFIX,ggpht.com,🎥 流媒体",
  "DOMAIN-SUFFIX,fonts.googleapis.com,🎥 流媒体",
  "RULE-SET,STREAM,🎥 流媒体",

  "GEOSITE,telegram,✈️ Telegram",
  "DOMAIN-SUFFIX,t.me,✈️ Telegram",
  "DOMAIN-SUFFIX,tdesktop.com,✈️ Telegram",
  "DOMAIN-SUFFIX,telegra.ph,✈️ Telegram",
  "DOMAIN-SUFFIX,telegram.me,✈️ Telegram",
  "DOMAIN-SUFFIX,telegram.org,✈️ Telegram",
  "DOMAIN-SUFFIX,telesco.pe,✈️ Telegram",
  "RULE-SET,TELEGRAM_IP,✈️ Telegram,no-resolve",

  "GEOSITE,github,🐙 GitHub",
  "DOMAIN-SUFFIX,github.com,🐙 GitHub",
  "DOMAIN-SUFFIX,githubusercontent.com,🐙 GitHub",
  "DOMAIN-SUFFIX,github.io,🐙 GitHub",
  "DOMAIN-SUFFIX,githubassets.com,🐙 GitHub",
  "DOMAIN-SUFFIX,ghcr.io,🐙 GitHub",

  "GEOIP,CN,DIRECT,no-resolve",
  "MATCH,🐟 漏网之鱼"
];

  return config;
};
