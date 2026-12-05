const main = (config, profileName) => {
  // ================= 0. 快捷自定义区 =================
  const customDirectList = [
    "deepseek.com",
    // ---- 字节跳动：核心 + 静态 + 点播/直播 CDN（补齐缺项）----
    "bytedance.com", "bytedance.net", "bytedance.org",
    "byteimg.com", "bytegecko.com", "bytegoofy.com",
    "bytecdn.cn", "bytetos.com", "byteacctimg.com", "byteeffecttos.com",
    "zjcdn.com", "pstatp.com", "snssdk.com", "zijieapi.com",
    "volces.com", "volcengine.com", "volccdn.com", "volcvod.com",
    "douyin.com", "douyincdn.com", "douyinvod.com", "douyinpic.com",
    "douyinstatic.com", "bdstatic.com", "douyinhls.com",
    "douyinec.com", "douyinact.com", "douyinmusic.com", "douyinliving.com",
    "iesdouyin.com", "iesdouyin.net", "amemv.com",
    "ixigua.com", "ixiguavideo.com",
    "toutiao.com", "toutiaostatic.com", "toutiaoimg.com", "toutiaocdn.com",
    "hongguoduanju.com", "hongguomj.com",
    "fqnovel.com", "fqnovelstatic.com", "changdunovel.com", "novelfm.com",
    // 穿山甲广告 SDK：红果/番茄解锁依赖，放行防无限重试卡死
    "pangolin-sdk-toutiao.com", "pglstatp-toutiao.com", "pangolin.snssdk.com",
    // ---- 腾讯 / 微信 ----
    "qq.com", "wechat.com", "weixin.qq.com",
    "qpic.cn", "qlogo.cn", "gtimg.com", "gtimg.cn",
    "servicewechat.com", "tenpay.com", "myqcloud.com", "tencent-cloud.net"
  ];
    // ---- 黑名单强制走代理
  const customProxyList = ["域名", "域名", "域名"];

  // ================= 1. 节点清洗 =================
  const rawProxies = Array.isArray(config.proxies) ? config.proxies : [];
  const invalidKeywords = [
    "剩余流量","套餐到期","距离下次","官网","地址","重置","过期",
    "Expire","Traffic","维护","故障","下线","测试"
  ];
  const validProxies = rawProxies.filter(
    (p) => p && p.name && !invalidKeywords.some((kw) => p.name.includes(kw))
  );

  const tagProtocol = (proxy) => {
    const typeMap = {
      vless:"VLESS", vmess:"VMess", trojan:"Trojan", ss:"SS", ssr:"SSR",
      hysteria2:"HY2", hysteria:"HY", tuic:"TUIC", anytls:"AnyTLS", wireguard:"WG"
    };
    const tag = typeMap[(proxy.type || "").toLowerCase()];
    if (!tag) return proxy.name;
    if (new RegExp("\\[" + tag + "\\]", "i").test(proxy.name)) return proxy.name;
    return "[" + tag + "] " + proxy.name;
  };

  const relayNodes = [], normalNodes = [];
  validProxies.forEach((p) => {
    p["ip-version"] = "ipv4-first";   // 兼容 IPv6-only 机场域名
    p["udp"] = true;
    if (p.name.includes("链式代理") || p.name.includes("链式落地") || p.name.includes("落地") || p["dialer-proxy"]) {
      let cleanName = p.name;
      ["链式代理 - ","链式落地 - ","落地 - "].forEach((pre) => {
        if (cleanName.includes(pre)) cleanName = cleanName.split(pre).pop();
      });
      cleanName = cleanName.replace("手动节点 - ", "");
      p.name = "🔗 链式落地 - " + tagProtocol({ ...p, name: cleanName.trim() });
      p["dialer-proxy"] = "🚀 链式前置";
      relayNodes.push(p.name);
    } else {
      p.name = tagProtocol(p);
      normalNodes.push(p.name);
    }
  });
  config.proxies = validProxies;

  const allNormal = normalNodes.length ? normalNodes : ["DIRECT"];
  const allRelay  = relayNodes.length ? relayNodes : allNormal;

  // ================= 2. 地区分组 =================
  const matchKeywords = (name, kws) => kws.some((k) => name.toLowerCase().includes(k.toLowerCase()));
  const regions = [
    { group:"🇭🇰 香港节点", speed:"⚡️ 🇭🇰 香港 - 自动测速", kw:["港","HK","Hong Kong","HongKong"] },
    { group:"🇹🇼 台湾节点", speed:"⚡️ 🇹🇼 台湾 - 自动测速", kw:["台","TW","Taiwan","Taipei","新北","彰化"] },
    { group:"🇺🇸 美国节点", speed:"⚡️ 🇺🇸 美国 - 自动测速", kw:["美","US","United States","America","Los Angeles","San Jose","Seattle","Dallas","Chicago","New York","Silicon","凤凰城","圣何塞","洛杉矶","西雅图"] },
    { group:"🇩🇪 德国节点", speed:"⚡️ 🇩🇪 德国 - 自动测速", kw:["德","DE","Germany","Frankfurt","法兰克福"] },
    { group:"🇯🇵 日本节点", speed:"⚡️ 🇯🇵 日本 - 自动测速", kw:["日","JP","Japan","Tokyo","Osaka","东京","大阪"] },
    { group:"🇸🇬 新加坡节点", speed:"⚡️ 🇸🇬 新加坡 - 自动测速", kw:["新","SG","Singapore","狮城"] }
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
  interval: 900, tolerance: 50, "interrupt-exist-connections": false,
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

  // AI 排除：港/中/回国/俄 等不受支持地区
const aiExcludeKw = ["港","HK","Hong Kong","HongKong","中","CN","回国","Domestic","俄","RU","Russia"];

// 家宽/住宅/原生 关键词（根据你节点命名自行增删）
const homeBroadbandKw = [
  "家宽","住宅","Residential","家庭",
  "原生","原生IP","家宽IP",
  "IEPL","IPLC","专线"
];

// 地区 AI 友好度排序（家宽永远最优先）
const aiPriorityOrder = [
  ["美","US","United States","America","Los Angeles","San Jose","Seattle","Dallas","Chicago","New York","Silicon","凤凰城","圣何塞","洛杉矶","西雅图"],
  ["日","JP","Japan","Tokyo","Osaka","东京","大阪"],
  ["新","SG","Singapore","狮城"],
  ["台","TW","Taiwan","Taipei","新北","彰化"],
  ["德","DE","Germany","Frankfurt","法兰克福"]
];
const getAiRank = (name) => {
  if (matchKeywords(name, homeBroadbandKw)) return -1;  // 家宽永远第一
  const idx = aiPriorityOrder.findIndex((kws) => matchKeywords(name, kws));
  return idx === -1 ? 99 : idx;
};

const aiCandidateNodes = allNormal.filter((n) => !matchKeywords(n, aiExcludeKw));
const sortedAiNodes = [...aiCandidateNodes].sort((a, b) => getAiRank(a) - getAiRank(b));

// 家宽节点单独拆出来
const homeAiNodes = sortedAiNodes.filter((n) => matchKeywords(n, homeBroadbandKw));

const finalAiNodes = sortedAiNodes.length ? sortedAiNodes : allNormal;
const finalHomeAiNodes = homeAiNodes.length ? homeAiNodes : finalAiNodes;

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
  if (!config["external-controller"]) {
  config["external-controller"] = "127.0.0.1:9090";
}

  config["profile"] = { "store-selected": true, "store-fake-ip": true };

  config["tun"] = Object.assign({}, config.tun, {
    enable: true,
    stack: "system",                        // ★ 关键：UDP 不再走 gvisor
    mtu: 1500,                              // ★ 补上 MTU
    "auto-route": true,
    "auto-detect-interface": true,
    "strict-route": false,
    "dns-hijack": ["any:53", "tcp://any:53"]
  });

  // 地理库：多镜像 + 自动更新，避免单点失效导致国内流量误走代理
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
      HTTP: { ports: [80, "8080-8880"], "override-destination": true }
    },
    "skip-domain": [
      "+.push.apple.com",
      "+.mijia.iot.mi.com",
      ...customDirectList.map((d) => "+." + d)
    ]
  };

  // ================= 4. DNS =================
  const dnsGoogle = h + "8.8.8.8" + "/dns-query#DNS";
  const dnsCloudflare = h + "1.1.1.1" + "/dns-query#DNS";
  const cnDns = ["223.5.5.5", "119.29.29.29"];

  config["dns"] = {
  enable: true,
  ipv6: true,                             // 与全局一致，开启 IPv6 解析
  "prefer-ipv4": true,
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
    "proxy-server-nameserver": cnDns,
    "direct-nameserver": cnDns,
    "direct-nameserver-follow-policy": true,
    nameserver: [dnsGoogle, dnsCloudflare, ...cnDns],
    "nameserver-policy": {
      "geosite:private": cnDns,
      "geosite:cn": cnDns,
      ...Object.fromEntries(customDirectList.map((d) => ["+." + d, cnDns])),
      "+.googleapis.com": [dnsGoogle, dnsCloudflare],
      "+.gstatic.com": [dnsGoogle, dnsCloudflare],
      "geosite:geolocation-!cn": [dnsGoogle, dnsCloudflare]
    }
  };

  // ================= 5. 策略组 =================
  const aiSelectList = [
  "🤖 AI 家宽自动",
  "🤖 AI 家宽故障转移",
  "🤖 AI 自动",
  "🤖 AI 故障转移",
  "👋 手动切换",
  "🔗 链式落地",
  ...activeRegionGroups,
  ...allNormal
];
  const appSelectList = ["♻️ 自动选择","👋 手动切换","🔗 链式落地", ...activeRegionGroups, ...allNormal, "DIRECT"];

  config["proxy-groups"] = [
    createTestGroup("DNS", "url-test", allNormal, true),
    createSelectGroup("🌍 总出口", ["♻️ 自动选择","🔯 故障转移","👋 手动切换","🔗 链式落地", ...activeRegionGroups, "DIRECT"]),
    createSelectGroup("👋 手动切换", ["🔗 链式落地", ...allNormal]),
    createSelectGroup("🔗 链式落地", allRelay),
    createSelectGroup("🚀 链式前置", ["♻️ 自动选择", ...activeRegionGroups, ...normalNodes, "DIRECT"]),
    createTestGroup("♻️ 自动选择", "url-test", allNormal, false),
    createTestGroup("🔯 故障转移", "fallback", allNormal, false),
    // ★ 默认 DIRECT：避免广告 SDK 被拒后无限重试导致红果/番茄卡死
    createSelectGroup("🎬 视频广告", ["DIRECT", "REJECT"]),
    createSelectGroup("🎥 流媒体", appSelectList),
    createSelectGroup("✈️ Telegram", appSelectList),
    createSelectGroup("🐙 GitHub", appSelectList),
    createTestGroup("🤖 AI 家宽自动",   "url-test", finalHomeAiNodes, false, aiTestUrl, { "expected-status": "200-399", "max-failed-times": 3 }),
createTestGroup("🤖 AI 家宽故障转移", "fallback", finalHomeAiNodes, true,  aiTestUrl, { "expected-status": "200-399" }),
createTestGroup("🤖 AI 自动",       "url-test", finalAiNodes,     true,  aiTestUrl, { "expected-status": "200-399", "max-failed-times": 3 }),
createTestGroup("🤖 AI 故障转移",   "fallback", finalAiNodes,     true,  aiTestUrl, { "expected-status": "200-399" }),
createSelectGroup("🤖 智能 AI", aiSelectList),
    createSelectGroup("🐟 漏网之鱼", ["🌍 总出口","♻️ 自动选择","🔯 故障转移","👋 手动切换","🔗 链式落地", ...activeRegionGroups, "DIRECT"]),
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
    "DOMAIN-SUFFIX,auth0.openai.com,🤖 智能 AI",
    "DOMAIN-SUFFIX,anthropicusercontent.com,🤖 智能 AI",
    "DOMAIN-SUFFIX,notebooklm.google.com,🤖 智能 AI",
    "DOMAIN-SUFFIX,clients6.google.com,🤖 智能 AI",
    "DOMAIN-SUFFIX,api.githubcopilot.com,🤖 智能 AI",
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
    // ★ 收窄：不再把整个 googleapis/gstatic 丢代理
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
    "RULE-SET,ADS,🎬 视频广告",
    "GEOSITE,cn,DIRECT",
    "DOMAIN-SUFFIX,cn,DIRECT",
    "RULE-SET,CN_IP,DIRECT,no-resolve",   // ★ 库失效兜底
    "GEOIP,CN,DIRECT",
    "MATCH,🐟 漏网之鱼"
  ];

  return config;
};
