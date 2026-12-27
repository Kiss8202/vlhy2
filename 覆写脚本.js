const main = (config, profileName) => {
  // ================= 0. 快捷自定义区：自定义直连 / 自定义代理 =================
  const customDirectList = [
    // 国内常用服务兜底直连（规则集漏网时用）
    "deepseek.com",
    // 腾讯 / 微信
    "qq.com", "qpic.cn", "qlogo.cn", "gtimg.com", "servicewechat.com", "tenpay.com",
    // 阿里 / 淘宝
    "taobao.com", "tmall.com", "alicdn.com", "aliyun.com", "aliyuncs.com",
    // 京东
    "jd.com", "360buyimg.com", "jdstatic.com",
    // B 站
    "bilibili.com", "bilivideo.com", "bilivideo.cn", "b23.tv",
    // 抖音 / 字节核心
    "douyin.com", "douyincdn.com", "douyinvod.com", "douyinpic.com", "douyinstatic.com",
    "iesdouyin.com", "snssdk.com", "amemv.com", "pstatp.com", "byteimg.com",
    "bytedance.com", "bytedance.net", "bytecdn.cn", "toutiao.com", "toutiaoimg.com",
    "toutiaostatic.com", "ixigua.com", "zijieapi.com", "feelgood.cn", "douyinliving.com",
    // 知乎 / 网易 / 新浪
    "zhihu.com", "zhimg.com", "163.com", "netease.com", "weibo.com", "weibo.cn", "sinaimg.cn",
    // 百度
    "baidu.com", "bdstatic.com"
  ];
  const customProxyList = [];
  // ================= 自定义分流组配置（数组驱动，可无限扩展） =================
  // 每个条目 = 一个独立分流组：组名 + 域名列表（含全部子域名）。
  // 加新组只需添一个 { name, domains } 条目，策略组 / 分流规则 / DNS policy / 组名占位全自动生成。
  // 各组默认跟随总出口，在客户端里各自独立切换（自动/手动/落地/地区/单节点/直连），互不影响。
  // 注意：
  // 1. 不要加已有专属组的域名（如 github.com、youtube.com），否则会抢在专属组之前命中；
  // 2. 同一域名写进多个组时，排在前面的组优先；
  // 3. 域名默认按境外处理（固定走境外 DoH 防污染），组内切 DIRECT 也不落国内 DNS。
  const customRouteGroups = [
  { name: "🎯 YouTube 分流", domains: [
    "youtube.com",
    "youtu.be",
    "googlevideo.com",
    "ytimg.com",
    "ggpht.com",
    "youtube-nocookie.com",
    "yt.be",
    "ytstatic.com",
    "youtubei.googleapis.com",     // YouTube API，不属于 youtube.com
    "yt3.ggpht.com",
    "yt4.ggpht.com",
  ] },
    { name: "🎯 自定义分流", domains: [
      "google.com",
      "gstatic.com",
      "googleusercontent.com",
    ] },
    // { name: "🎯 自定义分流 2", domains: [
      // 以后需要时加，例如：
      // "example.com",
    // ] },
  ];

  // ================= 1. 地区定义（唯一定义处，AI 排序复用，避免两处维护） =================
  const regions = [
    { group: "🇭🇰 香港节点", speed: "⚡️ 🇭🇰 香港 - 自动测速", kw: ["香港", "HK", "Hong Kong", "HongKong"] },
    { group: "🇹🇼 台湾节点", speed: "⚡️ 🇹🇼 台湾 - 自动测速", kw: ["台湾", "TW", "Taiwan", "Taipei", "新北", "彰化"] },
    { group: "🇺🇸 美国节点", speed: "⚡️ 🇺🇸 美国 - 自动测速", kw: ["美国", "US", "United States", "America", "Los Angeles", "San Jose", "Seattle", "Dallas", "Chicago", "New York", "Silicon", "凤凰城", "圣何塞", "洛杉矶", "西雅图"] },
    { group: "🇩🇪 德国节点", speed: "⚡️ 🇩🇪 德国 - 自动测速", kw: ["德国", "DE", "Germany", "Frankfurt", "法兰克福"] },
    { group: "🇯🇵 日本节点", speed: "⚡️ 🇯🇵 日本 - 自动测速", kw: ["日本", "JP", "Japan", "Tokyo", "Osaka", "东京", "大阪"] },
    { group: "🇸🇬 新加坡节点", speed: "⚡️ 🇸🇬 新加坡 - 自动测速", kw: ["新加坡", "SG", "Singapore", "狮城"] }
  ];

  // 固定策略组名 + 内置策略：预先占位，防止节点改名后与组名撞名
  const builtinPolicies = ["DIRECT", "REJECT", "PASS"];
  const fixedGroupNames = [
    "DNS", "🌍 总出口", ...customRouteGroups.map((g) => g.name), "👋 手动切换", "🔗 链式落地", "🚀 链式前置",
    "♻️ 自动选择", "🔯 故障转移", "🎬 视频广告", "🎥 流媒体", "✈️ Telegram", "🐙 GitHub",
    "🤖 AI-家宽", "🤖 AI-原生", "🤖 AI-其他", "🤖 AI 自动降级", "🤖 智能 AI", "🐟 漏网之鱼",
    "🌐 其他地区", "⚡️ 🌐 其他 - 自动测速"
  ];

  // ================= 2. 关键词匹配（正则预编译缓存 + 三字母机场代码变体） =================
  // 修复：HKG/TWN/JPN/SGP/USA/DEU/RUS 等常见命名现在能正确命中地区
  // 修复：CN2 / CN-2 / CN 2 统一视为线路标签，不判定为中国节点
  const boundaryPatterns = {
    us: "us(?:a)?", de: "de(?:u)?", hk: "hk(?:g)?", tw: "tw(?:n)?",
    jp: "jp(?:n)?", sg: "sg(?:p)?", ru: "ru(?:s)?", cn: "cn(?![- ]?2)", isp: "isp"
  };
  const regexCache = new Map();
  const matchKeywords = (name, kws) => kws.some((k) => {
    const lower = k.toLowerCase();
    let re = regexCache.get(lower);
    if (re === undefined) {
      const b = boundaryPatterns[lower];
      re = b ? new RegExp("(^|[^a-z])" + b + "($|[^a-z])", "i") : null;
      regexCache.set(lower, re);
    }
    if (re) return re.test(name);
    return name.toLowerCase().includes(lower);
  });

  // ================= 3. 节点清洗 =================
  const rawProxies = Array.isArray(config.proxies) ? config.proxies : [];
  // 无歧义的信息节点关键词：子串匹配即可
  const infoSubstring = ["剩余流量", "套餐到期", "距离下次", "expire", "traffic"];
  // 有歧义的关键词：仅当出现在名称开头、或后面紧跟冒号时才判为信息节点
  // 修复：避免"以下线路请选香港"这类正常节点因含"下线"被误杀
  const infoAmbiguous = ["官网", "地址", "重置", "过期", "维护", "故障", "下线", "测试"];
  const isInfoNode = (name) => {
    const lower = name.toLowerCase();
    if (infoSubstring.some((k) => lower.includes(k))) return true;
    const trimmed = name.trim();
    return infoAmbiguous.some((k) =>
      trimmed.startsWith(k) || name.includes(k + "：") || name.includes(k + ":")
    );
  };
  const validProxies = rawProxies.filter(
    (p) => p && typeof p.name === "string" && p.name.trim() && !isInfoNode(p.name)
  );

  const tagProtocol = (p) => (p.type ? `${p.name} [${p.type}]` : p.name);
  const relayNodes = [], normalNodes = [];
  const usedNames = new Set([...builtinPolicies, ...fixedGroupNames, ...regions.flatMap((r) => [r.group, r.speed])]);
  const makeUnique = (n) => {
    if (!usedNames.has(n)) { usedNames.add(n); return n; }
    let i = 2;
    while (usedNames.has(n + " #" + i)) i++;
    const final = n + " #" + i;
    usedNames.add(final);
    return final;
  };

  const relayMarker = /链式代理|链式落地/;
  const renameMap = new Map(); // 旧名 -> 新名，用于修正订阅原有的 dialer-proxy 引用
  validProxies.forEach((p) => {
    p["ip-version"] = "ipv4-prefer"; // IPv4 优先，无 IPv4 记录时回退 IPv6
    if (p["udp"] === undefined) p["udp"] = true;
    const oldName = p.name;
    const isRelayByName = relayMarker.test(p.name);
    if (isRelayByName || p["dialer-proxy"]) {
      let cleanName = p.name;
      ["链式代理 - ", "链式落地 - ", "落地 - "].forEach((pre) => {
        if (cleanName.includes(pre)) cleanName = cleanName.split(pre).pop();
      });
      cleanName = cleanName.replace("手动节点 - ", "");
      p.name = makeUnique("🔗 链式落地 - " + tagProtocol({ ...p, name: cleanName.trim() }));
      if (!isRelayByName && p["dialer-proxy"]) {
        // 修复：订阅自带 dialer-proxy 的节点保留原链式语义，改名后再重映射
        p._originalDialer = p["dialer-proxy"];
      } else {
        p["dialer-proxy"] = "🚀 链式前置";
      }
      relayNodes.push(p.name);
    } else {
      p.name = makeUnique(tagProtocol(p));
      normalNodes.push(p.name);
    }
    renameMap.set(oldName, p.name);
  });
  // 第二遍：把原有 dialer-proxy 指向重映射到改名后的节点
  // 目标缺失 / 指向自身 / 指向另一个链式节点（可能成环）时，回退到统一前置组
  const relaySet = new Set(relayNodes);
  validProxies.forEach((p) => {
    if (p._originalDialer !== undefined) {
      const mapped = renameMap.get(p._originalDialer);
      p["dialer-proxy"] = (mapped && mapped !== p.name && !relaySet.has(mapped)) ? mapped : "🚀 链式前置";
      delete p._originalDialer;
    }
  });
  config.proxies = validProxies;

  const allNormal = normalNodes.length ? normalNodes : ["DIRECT"];
  const hasRelay = relayNodes.length > 0;
  // UDP 系节点检测：Hysteria/Hysteria2/TUIC 服务器监听 UDP（常见 UDP 443），
  // 订阅里存在这类节点时自动跳过 QUIC 拦截规则，避免断节点
  const hasUdpNodes = validProxies.some((p) => ["hysteria", "hysteria2", "tuic"].includes(String(p.type || "").toLowerCase()));

  // ================= 4. 地区分组 =================
  const generalTestUrl = "http://www.gstatic.com/generate_204";
  // 注意：该探测端点对机房 IP 可能返回 403，"探测失败"不完全等价于 AI 服务不可用
  const aiTestUrl = "https://ios.chat.openai.com/public-api/mobile/server_status/v1";
  const builtinSet = new Set(builtinPolicies);
  const createSelectGroup = (name, proxies) => ({ name, type: "select", proxies, "interrupt-exist-connections": false });
  // 测速间隔 900s 降低后台耗电；expected-status 显式声明，消除内核版本默认值差异
  const createTestGroup = (name, type, proxies, hidden = false, customUrl = generalTestUrl, extra = {}) => {
    // 修复：成员只剩内置策略（空订阅兜底 DIRECT）时降级为 select，避免内核对纯内置策略测速组报错
    if (proxies.every((p) => builtinSet.has(p))) {
      return { name, type: "select", proxies, hidden, "interrupt-exist-connections": false };
    }
    return {
      name, type, proxies, hidden, url: customUrl, interval: 900,
      "expected-status": "200-299",
      ...(type === "url-test" ? { tolerance: 50 } : {}),
      "interrupt-exist-connections": false,
      ...extra
    };
  };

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

  // ================= 5. AI 分层 =================
  // AI 排除：港/中/回国/俄 等不受支持地区
  const aiExcludeKw = ["香港", "HK", "Hong Kong", "HongKong", "中国", "China", "CN", "回国", "Domestic", "俄罗斯", "RU", "Russia"];
  const residentialKw = ["家宽", "住宅", "Residential", "家庭", "家宽IP"];
  const nativeKw = ["原生", "原生IP", "ISP"];
  // 地区 AI 友好度排序：直接复用 regions 的关键词，不再重复维护一份美国列表
  const regionKw = (g) => regions.find((r) => r.group.includes(g)).kw;
  const aiPriorityOrder = ["美国", "日本", "新加坡", "台湾", "德国"].map(regionKw);
  const getAiRank = (name) => {
    const idx = aiPriorityOrder.findIndex((kws) => matchKeywords(name, kws));
    return idx === -1 ? 99 : idx;
  };
  const byRegion = (arr) => [...arr].sort((a, b) => getAiRank(a) - getAiRank(b));
  // 台湾豁免：含 台湾/TW/Taiwan 的节点不因 "中国"/"CN"/"China" 被误排除
  const taiwanKw = ["台湾", "TW", "Taiwan", "Taipei"];
  const aiCandidateNodes = allNormal.filter((n) => {
    if (matchKeywords(n, taiwanKw)) return true;
    return !matchKeywords(n, aiExcludeKw);
  });
  const aiPool = aiCandidateNodes.length ? aiCandidateNodes : allNormal;
  // 三层互斥过滤：家宽 / 原生 / 其他
  const aiTier1 = byRegion(aiPool.filter((n) => matchKeywords(n, residentialKw)));
  const aiTier2 = byRegion(aiPool.filter((n) => !matchKeywords(n, residentialKw) && matchKeywords(n, nativeKw)));
  const aiTier3 = byRegion(aiPool.filter((n) => !matchKeywords(n, residentialKw) && !matchKeywords(n, nativeKw)));
  const aiTiers = [
    { name: "🤖 AI-家宽", nodes: aiTier1 },
    { name: "🤖 AI-原生", nodes: aiTier2 },
    { name: "🤖 AI-其他", nodes: aiTier3 }
  ].filter((t) => t.nodes.length);
  const aiTierGroups = aiTiers.map((t) =>
    createTestGroup(t.name, "url-test", t.nodes, true, aiTestUrl, { "max-failed-times": 5 })
  );
  const aiCascadeName = "🤖 AI 自动降级";
  const aiCascadeGroup = createTestGroup(
    aiCascadeName, "fallback", aiTiers.map((t) => t.name), true, aiTestUrl, { "max-failed-times": 2 }
  );
  
  // ================= 6. 全局：低开销优先 =================
  config["mode"] = "rule";
  config["log-level"] = "warning";
  config["ipv6"] = true;
  config["tcp-concurrent"] = false;
  config["unified-delay"] = true;
  config["find-process-mode"] = "off";
  config["global-client-fingerprint"] = "chrome";
  // 补上 [::] / :: 等公网监听写法的识别，锁定本地环回防止管理端口暴露
  const ec = config["external-controller"] || "";
  if (!ec || /^(0\.0\.0\.0|\[::\]|::|:)/.test(ec)) {
    config["external-controller"] = "127.0.0.1:9090";
  }
  config["profile"] = Object.assign({}, config.profile, { "store-selected": true, "store-fake-ip": true });
  config["tun"] = Object.assign({}, config.tun, {
    enable: true,
    stack: "mips",
    mtu: 1500,
    "auto-route": true,
    "auto-detect-interface": true,
    "strict-route": true,
    "dns-hijack": ["any:53", "tcp://any:53"],
    // 完全锥形 NAT，游戏联机/语音/P2P 打洞友好
    "endpoint-independent-nat": true,
    "inet4-address": ["172.19.0.1/30"],
    "inet6-address": ["fdfe:dcba:9876::1/126"],
    "route-address": [
      "0.0.0.0/1", "128.0.0.0/1",
      "::/1", "8000::/1"
    ]
  });
  const geoxBase = "https://" + "fastly.jsdelivr.net" + "/gh/MetaCubeX/meta-rules-dat@release/";
  config["geox-url"] = {
    geoip: geoxBase + "geoip.dat",
    geosite: geoxBase + "geosite.dat",
    mmdb: geoxBase + "country.mmdb"
  };
  config["geo-auto-update"] = true;
  config["geo-update-interval"] = 168;
  config["sniffer"] = {
    enable: true, "force-dns-mapping": false, "parse-pure-ip": true, "override-destination": false,
    // 开启 HTTP/TLS 嗅探提取域名供规则匹配，目标 IP 交由顶层 override-destination: false 统一保护
    sniff: { TLS: { ports: [443, 8443] }, HTTP: { ports: [80, "8080-8880"] } },
    "skip-domain": ["+.push.apple.com", "+.mijia.iot.mi.com", ...customDirectList.map((d) => "+." + d)],
    "skip-dst-address": [
      "127.0.0.0/8", "10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16",
      "169.254.0.0/16", "100.64.0.0/10",
      "0.0.0.0/8",
      "224.0.0.0/4",
      "::1/128", "fc00::/7", "fe80::/10",
      "ff00::/8"
    ]
  };

  // ================= 7. DNS =================
  // DoH 末尾 "#DNS" 表示通过下方策略组 "DNS" 发起查询，不可删除该组
  const dnsGoogle = "https://1.0.0.1/dns-query#DNS";
  const dnsCloudflare = "https://1.1.1.1/dns-query#DNS";
  const cnDns = ["223.5.5.5", "119.29.29.29"]; // 明文 IP：仅用于 bootstrap（解析 DoH 域名本身），必须是 IP
  // 安全修复：国内域名解析改用国内 DoH（加密），运营商看不到查询内容、无法劫持明文 53
  // 末尾 IP 形式 DoH 兜底：阿里 DoH 证书含 IP SAN，bootstrap 双挂时仍可加密解析
  const cnDoh = ["https://dns.alidns.com/dns-query", "https://doh.pub/dns-query", "https://223.5.5.5/dns-query"];
  const dohDns = ["https://dns.alidns.com/dns-query", "https://doh.pub/dns-query", "223.5.5.5"];
  config["dns"] = {
    enable: true, ipv6: true,
    "prefer-h3": false,
    "cache-algorithm": "arc",
    "enhanced-mode": "fake-ip", "fake-ip-range": "198.18.0.1/16",
    "fake-ip-filter-mode": "blacklist",
    "fake-ip-filter": [
      "geosite:private", "geosite:category-ntp", "*.lan", "*.local", "localhost",
      "*.arpa", "*.cn", "geosite:cn", ...customDirectList.map((d) => "+." + d)
    ],
    "use-hosts": true, "use-system-hosts": true, "respect-rules": true,
    "default-nameserver": cnDns,
    "proxy-server-nameserver": dohDns,
    // 安全修复：直连出口解析也用加密 DoH，不再有明文查询；
    // follow-policy 保持 true：命中下方 policy 的域名优先按 policy 解析
    "direct-nameserver": cnDoh,
    "direct-nameserver-follow-policy": true,
    nameserver: [dnsGoogle, dnsCloudflare],
    "nameserver-policy": {
      "geosite:private": cnDoh,
      "geosite:cn": cnDoh,
      ...Object.fromEntries(customDirectList.map((d) => ["+." + d, cnDoh])),
      ...Object.fromEntries(customProxyList.map((d) => ["+." + d, [dnsGoogle, dnsCloudflare]])),
      // 自定义分流域名固定走境外 DoH（经代理、加密）——
      // 即使把某个自定义分流组切到 DIRECT，解析也不会落到国内 DNS（防泄露/防污染）
      ...Object.fromEntries(customRouteGroups.flatMap((g) => g.domains.map((d) => ["+." + d, [dnsGoogle, dnsCloudflare]]))),
      "+.googleapis.com": [dnsGoogle, dnsCloudflare],
      "+.gstatic.com": [dnsGoogle, dnsCloudflare],
      // "+.netflix.com": ["5.5.5.5#🌍 总出口"],
      // "+.nflxvideo.net": ["5.5.5.5#🌍 总出口"],
      // "+.nflximg.net": ["5.5.5.5#🌍 总出口"],
      // "+.nflxext.com": ["5.5.5.5#🌍 总出口"],
    }
  };

  // ================= 8. 策略组 =================
  const aiRegionGroups = activeRegionGroups.filter((g) => !g.includes("香港"));
  const relayEntry = hasRelay ? ["🔗 链式落地"] : [];
  const aiSelectList = [
    aiCascadeName, "👋 手动切换", ...relayEntry, ...aiRegionGroups,
    ...(aiCandidateNodes.length ? aiCandidateNodes : allNormal)
  ];
  const appSelectList = ["♻️ 自动选择", "👋 手动切换", ...relayEntry, ...activeRegionGroups, ...allNormal, "DIRECT"];
  const relayGroups = hasRelay ? [
    createSelectGroup("🔗 链式落地", relayNodes),
    createSelectGroup("🚀 链式前置", ["♻️ 自动选择", ...activeRegionGroups, ...normalNodes, "DIRECT"])
  ] : [];
  config["proxy-groups"] = [
    // 安全修复：DNS 组由隐藏 url-test 改为可见 select，默认跟随自动选择；
    // 手动把总出口切到某地区时，可把 DNS 组也切到同一地区，保证 DNS 出口与浏览出口一致
    createSelectGroup("DNS", ["♻️ 自动选择", "🔯 故障转移", ...activeRegionGroups, ...allNormal]),
    createSelectGroup("🌍 总出口", ["♻️ 自动选择", "🔯 故障转移", "👋 手动切换", ...relayEntry, ...activeRegionGroups, "DIRECT"]),
    createSelectGroup("👋 手动切换", [...relayEntry, ...allNormal]),
    ...relayGroups,
    // 自定义分流组：按配置数组自动生成、常驻显示；默认跟随总出口，
    // 每组可独立切成 自动/故障转移/手动/链式落地/地区/单个节点/直连；域名列表为空的组不接管任何流量
    ...customRouteGroups.map((g) =>
      createSelectGroup(g.name, ["🌍 总出口", "♻️ 自动选择", "🔯 故障转移", "👋 手动切换", ...relayEntry, ...activeRegionGroups, ...allNormal, "DIRECT"])
    ),
    createTestGroup("♻️ 自动选择", "url-test", allNormal, false),
    createTestGroup("🔯 故障转移", "fallback", allNormal, false),
    // 修复：默认 REJECT，广告拦截开箱即用；想放行广告可手动切 DIRECT
    createSelectGroup("🎬 视频广告", ["REJECT", "DIRECT"]),
    createSelectGroup("🎥 流媒体", appSelectList),
    createSelectGroup("✈️ Telegram", appSelectList),
    createSelectGroup("🐙 GitHub", appSelectList),
    ...aiTierGroups,
    aiCascadeGroup,
    createSelectGroup("🤖 智能 AI", aiSelectList),
    createSelectGroup("🐟 漏网之鱼", ["🌍 总出口", "♻️ 自动选择", "🔯 故障转移", "👋 手动切换", ...relayEntry, ...activeRegionGroups, "DIRECT"]),
    ...regionGroupObjects
  ];

  // ================= 9. 规则集 =================
  const geositeBase = "https://fastly.jsdelivr.net/gh/MetaCubeX/meta-rules-dat@meta/geo/geosite/";
  const geoipBase = "https://fastly.jsdelivr.net/gh/MetaCubeX/meta-rules-dat@meta/geo/geoip/";
  const mrs = (base, file, behavior) => ({
    type: "http", format: "mrs", behavior,
    url: base + file + ".mrs", path: "./ruleset/" + file + ".mrs", interval: 86400
  });
  config["rule-providers"] = {
    ADS: mrs(geositeBase, "category-ads-all", "domain"),
    AI: mrs(geositeBase, "category-ai-!cn", "domain"),
    STREAM: mrs(geositeBase, "category-media", "domain"),
    TELEGRAM_IP: mrs(geoipBase, "telegram", "ipcidr"),
    CN_IP: mrs(geoipBase, "cn", "ipcidr")
  };

  // ================= 10. 规则 =================
  config["rules"] = [
    // 安全修复：DoT（853）一并拦截，防止应用自带 DoT 直连绕过本地 DNS
    "DST-PORT,853,REJECT-DROP",
    // QUIC（UDP 443）拦截：仅当订阅全是 TCP 系节点时启用，强制回落 TCP/TLS、分流指纹统一；
    // 订阅含 Hysteria/Hysteria2/TUIC（UDP 系）节点时自动跳过，防止断节点。
    // 不想要 QUIC 拦截时直接删除下面这一行即可
    ...(hasUdpNodes ? [] : ["AND,((NETWORK,udp),(DST-PORT,443)),REJECT-DROP"]),
    // WebRTC：STUN 端口静默丢弃（REJECT-DROP 不回 ICMP/RST，探测方更难感知代理存在）
    "DST-PORT,3478,REJECT-DROP",
    "DST-PORT,5349,REJECT-DROP",
    "DST-PORT,19302-19309,REJECT-DROP",
    // 域名拦截(冗余保险,覆盖 Google/Cloudflare 常用 STUN)
    "DOMAIN-SUFFIX,stun.l.google.com,REJECT-DROP",
    "DOMAIN-SUFFIX,stun1.l.google.com,REJECT-DROP",
    "DOMAIN-SUFFIX,stun2.l.google.com,REJECT-DROP",
    "DOMAIN-SUFFIX,stun3.l.google.com,REJECT-DROP",
    "DOMAIN-SUFFIX,stun4.l.google.com,REJECT-DROP",
    "DOMAIN-SUFFIX,stun.cloudflare.com,REJECT-DROP",

    "IP-CIDR,127.0.0.0/8,DIRECT,no-resolve",
    "IP-CIDR,10.0.0.0/8,DIRECT,no-resolve",
    "IP-CIDR,172.16.0.0/12,DIRECT,no-resolve",
    "IP-CIDR,192.168.0.0/16,DIRECT,no-resolve",
    "IP-CIDR,100.64.0.0/10,DIRECT,no-resolve",
    "IP-CIDR,169.254.0.0/16,DIRECT,no-resolve",
    "IP-CIDR6,::1/128,DIRECT,no-resolve",
    "IP-CIDR6,fc00::/7,DIRECT,no-resolve",
    "IP-CIDR6,fe80::/10,DIRECT,no-resolve",
    "DOMAIN-SUFFIX,local,DIRECT",
    ...customDirectList.map((d) => "DOMAIN-SUFFIX," + d + ",DIRECT"),
    ...customProxyList.map((d) => "DOMAIN-SUFFIX," + d + ",🌍 总出口"),
    "RULE-SET,ADS,🎬 视频广告",
    // 国内直连规则提前，避免国内音视频域名被 STREAM 截胡
    // 取舍说明：fake-ip 下末尾 GEOIP,CN,no-resolve 对域名连接基本不生效，
    // geosite 未收录的国内长尾域名会走"漏网之鱼"，需要时往 customDirectList 补域名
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
    "DOMAIN-SUFFIX,gemini.google.com,🤖 智能 AI",
    "DOMAIN-SUFFIX,aistudio.google.com,🤖 智能 AI",
    "DOMAIN-SUFFIX,generativelanguage.googleapis.com,🤖 智能 AI",
    "DOMAIN-SUFFIX,ai.google.dev,🤖 智能 AI",
    "DOMAIN-SUFFIX,makersuite.google.com,🤖 智能 AI",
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
    "DOMAIN-SUFFIX,anthropicusercontent.com,🤖 智能 AI",
    "DOMAIN-SUFFIX,notebooklm.google.com,🤖 智能 AI",
    "DOMAIN-SUFFIX,cursor.com,🤖 智能 AI",
    "DOMAIN-SUFFIX,cursor.sh,🤖 智能 AI",
    "DOMAIN-SUFFIX,codeium.com,🤖 智能 AI",
    "RULE-SET,AI,🤖 智能 AI",
    // 自定义分流：放在 AI 规则之后、流媒体/Telegram/GitHub 之前。
    // AI 子域名（gemini/aistudio/notebooklm 等）先被 AI 规则命中，仍走智能 AI；
    // 各分流组按数组顺序生成规则，同一域名出现在多个组时排前的组优先
    ...customRouteGroups.flatMap((g) => g.domains.map((d) => "DOMAIN-SUFFIX," + d + "," + g.name)),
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
