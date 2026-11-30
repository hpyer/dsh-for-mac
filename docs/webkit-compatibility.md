# DSH WebKit API 兼容审计

审计日期：2026-10-10。最低部署目标仍为 macOS 11；本次不安装或切换 DSH，不修改受管 npm 包。

## 发布代码范围

通过项目配置的腾讯云 npm registry 读取 `@deepseek-ai/dsh` 发布标签：`latest/next = 0.2.0-rc.2`，`alpha = 0.2.1-alpha.2`。检查本机这两个精确版本的发布产物，包括 `dsh-web-frontend` 页面入口和静态 JS、第一方 `client*.js`、延迟加载的终端、Excel、PDF，以及 PDF 内嵌 Worker 源码。分别扫描 135 和 140 个 JS 文件；检索结果再人工区分原生调用、库方法、注释和能力检测。

这是指定发布版本的 API 审计，不是对未来版本或所有 WebKit/CSS/JavaScript 语法的兼容保证。macOS 主版本不能单独决定 WebKit 能力，旧系统的不同补丁和 Safari/WebKit 更新也须实机复验。

## 新补丁

| API | 发布代码中的用途 | 兼容处理 |
| --- | --- | --- |
| `Object.hasOwn` | Cordis 页面入口、快捷键、对话和 PDF | 使用自有属性检测，兼容无原型对象与 Symbol 键 |
| `Array.at`、`String.at` | 弹窗焦点栈、对话事件末尾访问 | 支持负索引；越界返回 undefined |
| `Array.findLast/findLastIndex` | 对话消息选择与轨迹尾部定位 | 从末尾访问，保留空槽访问及回调 thisArg |
| `Array.toSorted/toReversed` | 模型、定时任务排序与 PDF 表头 | 返回普通数组，不改变原数组，空槽转为 undefined |
| `Symbol.dispose` | Session Controller 所有权释放、Gateway 清理 | 每个 realm 安装一个稳定 Symbol，重复注入不替换 |
| `structuredClone` | 设置操作快照、模型配置与 PDF 数据 | 保留循环引用、Map/Set、Date/RegExp、缓冲区和共享视图；支持 Blob/File 与常见 Error |
| `ArrayBuffer.transferToFixedLength` | PDF Worker 字体元数据编译 | 复制/截断/补零后通过原生 MessageChannel 同步脱离源缓冲区 |
| `Uint8Array.toBase64` | PDF 字体 data URL | 支持视图范围、padding 与 base64url；分段构建，避免大字体参数栈溢出 |
| `Response.bytes` | PDF 二进制资源读取 | 基于原生 arrayBuffer，保留 body 消费与失败语义 |
| `ReadableStream.values/@@asyncIterator` | PDF 文本流的 for-await 遍历 | 基于 getReader，串行化迭代请求；完成、失败、提前退出均释放锁，支持 preventCancel |
| `AbortSignal.throwIfAborted` | Gateway 流、HTML/Excel/PDF 预览 | 已取消时抛出原始 reason，包括显式 null |

实现位于 `WebKitLegacyAPIs.swift`。由 `WebKitCompatibility.script` 在文档开始加载时安装，且作为自包含函数前置到可识别的 PDF Worker Blob。只填补缺失 API，不替换已有实现；新增原型方法不可枚举。已有的 Promise、URL、RegExp、Map/Set、Iterator 等补丁继续保留。

WebKit 的原生支持时间可参见 [Safari 15.4](https://webkit.org/blog/12445/new-webkit-features-in-safari-15-4/)（hasOwn、structuredClone、at、findLast）、[Safari 17.4](https://webkit.org/blog/15063/webkit-features-in-safari-17-4/)（ArrayBuffer 转移）、[Safari 18.0](https://webkit.org/blog/15865/webkit-features-in-safari-18-0/)（Response.bytes）以及 [Safari 26.4](https://webkit.org/blog/17862/webkit-features-for-safari-26-4/)（ReadableStream 异步迭代）。

## 边界与已有上游回退

- structuredClone 回退只支持上述 DSH 数据类型；不支持的宿主对象（例如 ImageBitmap、MessagePort）和非 ArrayBuffer transfer 会明确抛出 DataCloneError，不会降级成空对象。已有原生 structuredClone 的系统不受此限制。失败序列化不脱离源缓冲区，循环和共享引用不通过 JSON 丢失。
- xterm 的 OffscreenCanvas 字符测量失败后会回退到 DOM 测量；requestIdleCallback 缺失时已有定时器回退。PDF 对 ImageDecoder、Float16Array、OffscreenCanvas 做能力检测；常规流解压失败后回到内置解析器。本次保留这些路径，不伪造图形或压缩能力。PDF 签名编辑涉及额外 CompressionStream 能力，不属于本次常规文档预览验证。
- WeakRef 的垃圾回收语义与正则/模块等引擎语法不能由这些 API 补丁完整模拟；不安装强引用假 WeakRef，也不改写发布包。未在所有 macOS 11 小版本上验证完整 DSH 页面，不能把当前机器的模拟测试当成旧系统实测。

## 验证

### 文档二进制响应与 Blob 类型身份

2026-10-16 针对 `workspaceFiles/readBytes failed: connection: invalid binary response fields`，检查本机 DSH `0.2.1-alpha.2`、`0.2.1-alpha.4` 的连接与文档预览发布代码。`parseBinaryResponse` 通过原生 `Response.formData()` 解码附件，并要求附件满足 `instanceof Blob`。原 PDF Worker 补丁将全局 Blob 替换为其子类，原生 File、Blob.slice、Response.blob/formData 返回对象不属于这个子类，因而被当作非法字段拒绝。真实 WKWebView 回归测试在修复前复现这些类型身份失败及二进制读取失败。

修复仅将 Blob 构造包装改为 Proxy + Reflect.construct，保留原生 prototype 与子类 newTarget；可识别的 PDF Worker 仍注入同一套兼容代码，普通 Blob 参数直接交给原生构造器，不修改 DSH 响应或放宽上游校验。

两个版本中，Word（doc/docx）和 PPT（ppt/pptx）在转换预览前先通过 readBytes 读取一个字节以校验文件访问；Excel（xlsx/xls/csv/tsv）、PDF、图片、HTML 及 HTML 相对资源也走字节读取，均可能被同一错误阻断。文本、Markdown 与代码正文使用分页文本读取，不直接依赖这个二进制校验；其关联图片等资源另需检查。

新增测试在真实 WKWebView 强制触发兼容包装，验证 File、slice、Response.blob、Blob 子类，以及原生 multipart 解码后的类型与字节。覆盖代表性的 Word/PPT 单字节响应、Excel/PDF/图片/HTML/CSV/TSV 响应及空附件；测试载荷为合成字节，不是完整文档，不宣称已验证各格式渲染。完整 `swift test` 通过 58 项，原有真实 PDF Worker 测试也通过。用户原会话、Office 转换服务及旧版 macOS 的完整预览仍需人工复验。

### 回退旧版 DSH 时的草稿兼容

2026-10-10 使用 Xcode 调试构建和 LLDB 运行真实 DSH 页面，发现 0.2.0-rc.2 的外层及滚动区域均正常填满窗口，实际为空的是 `conversation.session`：恢复草稿时在 `setDraft` 中对非字符串调用 `replace`，触发 TypeError 并卸载该插槽。这不是已复现的外层高度塌缩；仅靠扩大高度补丁不能恢复消息。此前未提交的外层高度链改动已撤回，保留原有对话根节点 flex 补丁。

精确发布代码显示：0.2.1-alpha.1 开始在原 `dsh.conversation.<session>` localStorage 键中保存结构化草稿 `{text, references}`，旧版会话效果钩子仍把 `storedDraft` 当字符串。新增 `WebKitDraftCompatibility` 仅注入早于此边界的 DSH 页面，对已识别的结构提供读取投影，并在旧版写回时保留结构与其他字段。未编辑草稿的引用保持原样；文本编辑后，未触碰区域的引用保留或重定位，被编辑的引用变为普通文本。读取不迁移或清空数据，不更改服务端会话；新版 DSH 使用自己的解析路径。

实际复验 0.1.7-rc.2、0.2.0-rc.1、0.2.0-rc.2、0.2.1-alpha.1 和 0.2.1-alpha.2：会话插槽错误计数均为 0，消息区域正常挂载，输入框底部与 752px 的可用视口底部对齐。调试仅收集元素几何与静态代码错误位置，不输出草稿、会话正文、存储键中的会话标识或认证 URL；临时诊断已移除。自动测试验证匿名结构化草稿恢复、引用保留及编辑重定位、未知字段、非目标键和 sessionStorage、重复安装、存储失败语义，以及切换版本时只增删目标脚本。真实页面复验环境为 macOS 26.6.2，不等同于旧系统实测。

自动测试强制移除对应 API，验证数组不变性、空槽、负索引、循环克隆、共享视图、拒绝非法类型、大字体 Base64 和保留原生实现。在真实 WKWebView 中验证缓冲区脱离、克隆失败保留源数据、流取消/错误后的锁释放与 Response body 消费；真实 Worker 验证 PDF 字体缓冲区转移及 Base64。现有测试继续验证普通 Blob 不注入。

旧系统仍需人工验证：模型菜单、定时任务列表、会话与轨迹、设置保存、内嵌终端、PDF 普通/嵌入字体及文字选择，覆盖 macOS 11 与 macOS 13。仅使用隔离的测试会话与文档。

### 插件把文档撑高导致的底部条带（通用外壳钳制）

2026-11-05 用真实 WKWebView 复验 DshForMac 正在运行的 DSH 页面（1280×660，macOS 26.6.2）：dsh-pet 挂载后 `document.scrollingElement.scrollHeight` 为 678，视口高 660。原因是插件向 `<body>` 末尾追加了一个 0×0 的内联滤镜 SVG，WebKit 仍为行内元素保留一个行高的行盒，文档因此比视口高 18px。文档一旦被滚动（滚轮、焦点或程序化滚动），整个外壳上移，侧边栏到不了窗口底边，底部露出页面背景（浅色主题下即此前报告的“白边”）。

同一页面在本机 Electron 43.3.0（Chromium）对照测量也是 `scrollHeight 678 / clientHeight 660`：撑高文档不是 WebKit 独有，只是 Chromium 未滚动时表面看不出，而 WebKit 的滚动条与画布绘制让它更显眼。

DSH 是固定视口的外壳：实测 landing、插件、自动化任务、更多各视图的文档 `scrollHeight` 都等于 `clientHeight`（660），滚动全部发生在内层容器（例如插件页的 `pageBody` 为 1369/660）。因此兼容层不再按插件选择器打补丁（原先针对 dsh-pet 的 `.pet-chat`、`svg[data-dsh-pet-alpha-fix]` 规则已移除），改为钳制文档滚动本身：

```css
html, body {
  overflow: hidden;
  overflow: clip;
}
```

`overflow: clip`（Safari 16+）同时阻止程序化滚动；更旧的 WebKit 回退到 `hidden`，实测已能阻止视口滚动。真实页面复验：向 body 追加 240px 块后 `scrollHeight` 明显大于视口，但 `window.scrollTo`、`scrollTop` 赋值之后文档滚动位置仍为 0，内层滚动容器照常滚动（scrollTop 180/120）。该方案与插件名、插件实现和 DSH 版本无关，覆盖任何“向 body 追加行内节点”的模式；代价是如果某个插件确实依赖文档级滚动，内容会被外壳裁掉——这属于 DSH 的 slot/内层滚动模型之外，不作为兼容目标。`ConversationLayoutTests.testPluginsCannotScrollTheAppShell` 用通用场景回归（追加零尺寸 SVG 与普通块、尝试滚轮/程序化滚动、验证内层滚动仍可用）。

### dsh-pet 透明动画的黑底

dsh-pet 的动画素材是 VP9-alpha WebM。WebKit 能解码 VP9 但丢弃 alpha，透明区域渲染为黑底；官方 Electron 桌面端使用 Chromium，原生支持 VP9-alpha，所以同一插件在桌面端没有这个现象。插件已按 `prefersMov()` 在 macOS WebKit 上请求同名 `.mov`（HEVC-with-Alpha），dsh-pet 宿主在该文件缺失时回退 `.webm`。这是素材格式问题，不是页面布局补丁：DshForMac 的注入脚本不针对它做任何处理。

上游 Release `assets-mov` 提供 109 个与 webm 同名的 .mov（`dsh-pet-mov-assets-mov.zip`，约 80 MB）。放入 `~/.dsh/dsh-pet/main-animation/mov/` 后，本机真实 WKWebView 复验：`/dsh-pet-7340/thumb/main/<名称>.mov` 返回 200 `video/quicktime`，视频 `readyState=4`、640×360，透明区域透出页面背景，截图不再出现黑色矩形。这是 dsh-pet 的素材安装，不修改 DSH、插件代码或 DshForMac 的页面注入；DshForMac 也不自动下载第三方素材。素材响应带 `cache-control: max-age=3600`，安装后旧的回退 WebM 可能仍在有效期内被复用，必要时清理 WKWebView 缓存或等待过期。

### DSH 0.2.2-rc.5 浮动菜单的 CSS 锚点定位

2026-11-21 在 macOS 13.7.8（WebKit 16.6）复现：升级到 DSH 0.2.2-rc.5 后，模型选择、工作区选择、账号菜单、视图选项等所有浮动层都贴在视口左上角或左下角；同一页面在 macOS 26 正常，0.2.2-rc.1 也正常。检查发布 CSS 后确认，rc.5 的菜单与弹窗统一改用 CSS anchor positioning：`anchor-name`、`position-anchor`、`anchor()`、`anchor-size()`、`position-area: none` 以及 `@position-try`。WebKit 从 Safari 26 才开始实现这些特性；旧版 WebKit 丢弃含 `anchor()` 的 inset 声明，浮动层于是退回 `position: fixed` 的静态位置。共享菜单还把 `position-anchor` 和 `anchor-name` 通过 React 内联 style 写入，旧 WebKit 在写入 `CSSStyleDeclaration` 时就丢弃这些未知属性，页面代码之后也无法再读回。

兼容层新增 `Sources/DshForMac/Resources/anchor-positioning.js`，在文档开始注入，仅在 `CSS.supports('anchor-name: --x')` 为假时启用：

- 拦截 `CSSStyleDeclaration` 上锚点属性的读写，保留 React 内联的 `position-anchor` / `anchor-name`；
- 解析页面样式表的原始文本（`<style>` 与同源 `<link>`；CSSOM 已丢弃这些声明），按文档顺序合并匹配规则；
- 将 `anchor()` / `anchor-size()` 解析为像素，按 inset-modified containing block 与 `align-self` / `justify-self` 计算最终 `top` / `left`；
- 按 `position-try-fallbacks` 顺序尝试 `@position-try` 规则，取首个不溢出视口的方案；
- 在 DOM、样式、滚动和尺寸变化时重新计算；浏览器原生支持锚点定位时不安装任何补丁。

真实 WKWebView（macOS 13.7.8）复验 DSH 0.2.2-rc.5：账号菜单从视口角落修正到触发器上方并右对齐，工作区选择修正到触发器下方，模型选择右对齐触发器并保持 8px 间距；视图选项、更多菜单同样正确。合成页面覆盖上下/左右翻转、窗口兜底、`anchor-size()` 背景层和子菜单左右翻转。自动测试验证原生支持时跳过、内联属性保留、声明与 `@position-try` 解析、自定义属性回退、对齐以及 `safe` 溢出处理。

边界：只处理 DSH 使用的 `position: fixed` 浮动层，不改动绝对定位元素（其包含块是祖先元素）。不处理影子 DOM、构造样式表（`adoptedStyleSheets`）或需要百分比 anchor 侧边的规则，`@supports` 条件只做基础求值。样式表必须同源可读取（本机 DSH 服务满足）。macOS 11/12 未实机复验，原生 macOS 26 路径未改动。

2026-12-01 在 macOS 13.7.8（WebKit 16.6）复现：DSH `0.2.3-alpha.3` 的侧边栏紧凑悬停卡片（`HoverCard` 的 `.compact`）改用 CSS `position-area`（`inline-end span-block-end`）、`position-try-fallbacks` 翻转策略（`flip-inline`、`--dsh-hover-card-low flip-inline` 等）以及 `inset: 0 8px 8px`，并通过 React 内联样式设置 `positionAnchor` / `anchorName`。由于旧版兼容脚本仅识别 `anchor()` 与 CSS 中的 `position-anchor` 且未实现 `position-area` 网格区域和 `inset` 简写展开，WebKit 16.6 忽略 `position-area` 后将 `position: fixed; inset: 0 8px 8px;` 直接相对于视口生效，导致悬停弹窗贴在窗口左上角并撑满整个窗口高度。

`anchor-positioning.js` 已扩展支持：
- 追踪 React 内联写入的 `position-anchor` 目标与声明 `position-area` / `position-try-fallbacks` 的规则；
- 展开 `inset`（含逻辑 inset）与 `place-self` 简写声明，覆盖悬停卡片及各 `@position-try --dsh-*-viewport` 兜底规则；
- 实现 `position-area` 3×3 网格区域定位、区域内 inset 裁剪与默认贴锚对齐；
- 支持 `flip-inline`、`flip-block`、`flip-start` 及 `--rule flip-*` 组合回退策略，并以微任务调度首帧定位避免高度闪烁。

`WebKitAnchorPositioningTests` 已在 `JSContext` 与本机 macOS 13.7.8 真实 `WKWebView` 中覆盖紧凑 `HoverCard` 的右侧定位、底部 `--dsh-hover-card-low`、右侧边界 `flip-inline` 及窄视口上下回退。

### `URL.canParse` 缺失导致助手正文槽位全局退位

2026-12-01 在 macOS 13.7.8（WebKit 16.6）复查多个“会话看似无正文输出、仅显示过程条与底部操作/用量栏”的本地会话日志：会话本身均包含完整 `assistant/message` 文本块，问题出在前端渲染阶段。

DSH 在 `ui-primitives` 的 `parseFileLink` 中无保护调用 `URL.canParse(path)`（Safari 17.0 / macOS 14 才原生支持），该路径在 `0.2.2-rc.5`（内联打包在 `dsh-web-frontend`）已存在，在 `0.2.3-alpha.3` 中独立拆分到 `@deepseek-ai/dsh-client-ui-primitives`（用户反馈自 `0.2.2-rc.4` 起即受影响）。此外，`0.2.3-alpha.3` 的 `dsh-client-ui-connector-account`、`dsh-client-ui-connectors`、`dsh-client-ui-file-actions`、`dsh-client-ui-plugin-market` 与 `dsh-experimental-client-ui-forge` 也直接调用了 `URL.canParse`。

在 WebKit 16.6 中，只要任意一条助手 Markdown 消息渲染链接或图片触发 `parseFileLink`，就会抛出 `TypeError: URL.canParse is not a function`。该异常被 `dsh-client-ui-renderer` 在 `keyed` 槽位 `conversation.chat.node` 上的 `SlotErrorBoundary` 捕获后，会执行 `abdicate: true` 将 `assistant-step`（`AssistantNodeView`）从当前页面生命周期中永久退位（`deadCell`）；此后切换到任意其他会话或继续对话，即使回复不含链接，所有助手正文也都只渲染空占位，而同槽位下的 `turn-process` 与 `turn-tail` 仍正常显示。

兼容层在 `WebKitCompatibility.swift` 的 `needsStandardCompatibility` 与 `installStandardCompatibility` 中补齐非覆盖式的 `URL.canParse` 回退实现（基于 `new Constructor(input[, base])` 返回布尔值，支持分离调用并保留已有原生实现）。`WebKitCompatibilityTests` 在 `JSContext` 与本机 macOS 13.7.8 真实 `WKWebView` 中均已验证。
