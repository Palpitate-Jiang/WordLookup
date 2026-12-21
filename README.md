# 查词翻译 · WordLookup

macOS 全局划词工具。选中任意文字 → **⌥⌘D**（或右键 → 服务 → 查词 / 翻译），弹出浮窗显示音标、释义、专业释义、例句、百科与 **AI 语境解释**；也可以 **⌥⌘S** 框选屏幕区域，识别图中文字后走同样的查询链路，并针对划线内容继续追问（支持联网检索）。

本地词典离线可用；AI 能力需要用户自行配置任意 OpenAI 兼容的模型服务，仓库中不内置任何账号、密钥或私有接口地址。

## 功能

| 能力 | 说明 |
|---|---|
| 划词查询 | 全局热键 ⌥⌘D / 系统服务 / 菜单栏图标，支持单词、短语、整句、中文词 |
| 本地 + 在线词典 | macOS 内置牛津词典 → 有道 jsonapi → MyMemory 翻译 → 百度百科兜底 |
| 发音 | 单词、短语、整句均支持；音标旁「英 / 美」独立发音按钮，优先在线发音、失败回落系统语音 |
| 选词自动刷新 | 面板打开期间跟随选区自动切换；右上角 ↻ 或 ⌘R 手动刷新 |
| 截图识别 | ⌥⌘S 框选屏幕，优先多模态模型 OCR，失败或无配置时用本地 Vision OCR 兜底 |
| AI 语境解释 | 流式输出，说明词在 AI / 互联网技术语境中的含义、机制与易混概念，带本地缓存 |
| 追问 | 面板底部输入框，针对当前内容追问；地球图标切换联网检索，回答附引用来源 |

## 下载安装（Release）

到 [Releases](https://github.com/Palpitate-Jiang/WordLookup/releases) 下载 `WordLookup-<版本>-macOS-universal.zip`（Apple Silicon 与 Intel 通用，要求 macOS 11+），解压后把 `WordLookup.app` 拖进「应用程序」：

```bash
xattr -dr com.apple.quarantine /Applications/WordLookup.app
open /Applications/WordLookup.app
```

包为 ad-hoc 签名、未经 Apple 公证，首次打开若提示「无法验证开发者」，右键 → 打开，或执行上面那行 `xattr` 去掉隔离标记。

## 从源码构建

要求：macOS 11+，已安装 Xcode Command Line Tools（`swiftc`）。

```bash
git clone https://github.com/Palpitate-Jiang/WordLookup.git
cd WordLookup
./build.sh
```

`build.sh` 会编译单个 Swift 源文件、组装 `WordLookup.app` 并安装到 `~/Applications/WordLookup.app`。
如果本机钥匙串里有名为 `WordLookup Local` 的代码签名证书，会用它签名（重编译后权限与钥匙串授权更稳定）；没有则退化为 ad-hoc 签名。

发布打包（与 Release 附件一致：通用二进制 + ad-hoc 签名，只产出 `build/WordLookup.app`，不安装）：

```bash
PACKAGE=1 ./build.sh
zip -r WordLookup-1.0.0-macOS-universal.zip build/WordLookup.app
# 推荐用 ditto 打包，保留资源分叉与扩展属性（CI 里就是这么打的）
ditto -c -k --sequesterRsrc --keepParent build/WordLookup.app WordLookup-1.0.0-macOS-universal.zip
```

推 `v*` 标签时 GitHub Actions（`.github/workflows/release.yml`）会自动构建并创建 Release 附件。

首次使用需要授权：

- **辅助功能**：读取其他 App 的选中文字（菜单栏图标 →「辅助功能权限…」）
- **屏幕录制**：使用 ⌥⌘S 截图识别时按系统提示授权

## 使用

| 操作 | 效果 |
|---|---|
| ⌥⌘D | 查词 / 翻译当前选中内容 |
| ⌥⌘S | 框选屏幕区域并识别文字 |
| 右键 → 服务 → 查词 / 翻译 | 仅原生 App 有效；Electron 等自绘菜单的 App 请用热键 |
| 菜单栏图标 | 查词、截图识别、设置 AI 模型、外观（浅色 / 深色 / 跟随系统）、权限、退出 |

外观切换也可以走命令行：

```bash
defaults write com.jiang.wordlookup themeMode -string light   # light / dark / auto
```

## AI 模型配置（自定义）

所有模型相关配置由使用者自行提供，兼容任何 OpenAI 风格的 `POST /chat/completions` 服务（官方 API、第三方中转、本地 Ollama / LM Studio 等均可）。

**配置入口（任选其一）**

1. 菜单栏放大镜图标 →「设置 AI 模型…」，填好后点「保存」，验证连接成功才会写入 Key
2. 命令行参数（见下表）
3. 直接编辑 `~/Library/Application Support/WordLookup/config.json`（只放非敏感字段）

| 字段 | 必填 | 说明 |
|---|---|---|
| 接口地址 `baseURL` | 是 | 填到 `/v1` 为止，工具自动拼 `/chat/completions`；留空则 AI 功能不启用 |
| 模型 `model` | 是 | 对话模型名，需支持 OpenAI Chat Completions |
| API Key | 是 | 通过配置窗口或 `--set-key` 写入 macOS 钥匙串，**不落盘、不进仓库** |
| 视觉模型 `visionModel` | 否 | 截图识别、带图追问使用，需支持 `image_url` 输入；留空沿用 `model` |
| 图像模型 `imageModel` | 否 | 预留给图像生成 / 编辑能力，需支持 `/images/generations` |
| 视频模型 `videoModel` | 否 | 预留给视频生成能力，需支持 `/videos` |

`config.json` 示例（密钥不在此文件中）：

```json
{
  "baseURL": "https://your-endpoint.example/v1",
  "model": "your-chat-model",
  "visionModel": "your-vision-model",
  "imageModel": "your-image-model",
  "videoModel": "your-video-model"
}
```

**命令行配置**

```bash
BIN=~/Applications/WordLookup.app/Contents/MacOS/WordLookup
$BIN --set-base  "https://your-endpoint.example/v1"
$BIN --set-model "your-chat-model"
$BIN --set-vision "your-vision-model"   # 可留空字符串清除
$BIN --set-image "your-image-model"
$BIN --set-video "your-video-model"
$BIN --set-key   "<你的 API Key>"        # 写入钥匙串
$BIN --config                            # 查看当前配置（不显示密钥明文）
$BIN --selftest                          # 测试连接
```

**安全说明**

- API Key 仅保存在 macOS 登录钥匙串（`AfterFirstUnlock`），界面只显示末 4 位，日志只记录长度
- `config.json` 权限 600，只包含接口地址与模型名
- 适配其他服务商只需改上述字段，无需改代码
- 未配置模型时：本地词典、翻译、发音、截图本地 OCR 均正常，只有 AI 解释与追问不可用

## 数据源

| 层级 | 来源 | 说明 |
|---|---|---|
| 1 | macOS 内置牛津英汉汉英词典（`DCSCopyTextDefinition`） | 完全离线、毫秒级 |
| 2 | 有道词典 jsonapi | 专业释义、双语例句、真人发音 |
| 3 | 用户配置的大模型（OpenAI 兼容） | AI 语境解释、追问 |
| 4 | MyMemory 翻译 API | 整句 / 短语 / 中译英兜底 |
| 5 | 百度百科 / 维基百科 | 中文概念词百科定义，词典无词条且非专有名词时兜底 |

词典链路与 AI 链路并行发起：词典结果先出，AI 解释随后流式追加。

百科触发条件：中文、2–24 字、词典无词条、非专有名词。维基百科在国内网络通常不可达，2.5 秒超时后静默跳过；实际生效的是百度百科开放接口。

## 行为说明

- **单词**：标题 + 音标（英 / 美）+ 释义 + AI 语境 + 专业释义 + 例句
- **整句**：原文小字，译文大字
- **中文词**：中文释义 + 英文对译
- 音标行内按钮：`英 /…/ 🔊    美 /…/ 🔊`，点标签或喇叭均可发音；没有音标时右上角显示「英 🔊」「美 🔊」（中文为「读 🔊」）
- 发音优先在线 TTS，失败或超时回落系统语音（en-GB / en-US / zh-CN）
- 窗口在鼠标所在屏幕上部居中，高度上限 680pt，超出可滚动；深浅色跟随系统
- 同一词条的 AI 解释缓存在 `ai_cache.json`，上限约 400 条

## 截图识别

- 触发：⌥⌘S / 菜单栏「截图识别」/ 面板左上角相机按钮
- 流程：框选区域 → 多模态模型严格转录图中文字 → 识别结果作为查询内容走完整词典与 AI 链路
- 模型不可用或未配置时自动使用本地 Vision 框架 OCR（中文 + 英文），不耗 token
- 截图结果下的追问会把原图一并交给视觉模型；普通查词追问为纯文本
- 截图结果展示期间暂停选区自动刷新，防止旧选区覆盖识别内容

## 追问与联网检索

- 输入问题回车或点 ↑ 发送，回答追加在正文末尾并自动滚到底
- 输入框左侧地球图标切换联网：先检索再把摘要交给模型，回答标注 `[1][2]` 并列出引用来源
- 检索链路由程序自行实现：搜狗移动版 → 360 → 必应 RSS/HTML，逐路校验相关性（中文二元组覆盖率 ≥ 30%）；全部不合格时明确提示「联网检索未取得有效结果」，改为纯模型知识回答
- 追问不做多轮累加，每轮携带「划线原文 + 词典 / AI 解释 + 本轮检索结果」

## 调试命令

```bash
BIN=~/Applications/WordLookup.app/Contents/MacOS/WordLookup
$BIN --show "resilient"            # 直接弹出面板查询
$BIN --show-shot /path/to/img.png  # 走截图识别流程
$BIN --shot-test /path/to/img.png  # 只打印 OCR 结果（本地 + 模型）
$BIN --audio-test "hello"          # 检测在线发音可用性
$BIN --search-test "RAG"           # 检测联网检索
$BIN --ask-test "RAG" "它和微调的区别" web   # 命令行追问
$BIN --ui-config                   # 启动即打开模型配置窗口
```

## 文件位置

| 内容 | 路径 |
|---|---|
| 应用 | `~/Applications/WordLookup.app` |
| 配置与缓存 | `~/Library/Application Support/WordLookup/` |
| 调试日志 | `/tmp/wordlookup.log` |

## 已知限制

- 纯缩写（ROIC、CAGR 等）本地牛津无词条，只能依赖有道；都没有时只剩机器翻译
- 断网时退化为纯离线词典：无专业释义、无整句翻译、无 AI 解释；发音改由系统语音兜底
- 终端类 App 不响应系统文本服务，热键可用
- 自动刷新依赖目标 App 通过辅助功能接口暴露选区；Electron / 部分自绘编辑器读不到时按 ↻ 或 ⌘R
- MyMemory 免费额度有限，超限时翻译静默失败
- 百度百科接口对连续请求会返回空壳，代码重试一次，仍空则只展示已有内容
- 追问联网依赖抓取搜索结果页，搜索结果结构变化可能导致某一路失效（已有相关性校验与其他来源兜底）
- 图像模型、视频模型字段仅为配置预留，当前界面尚无生图 / 生成视频入口

## 许可

MIT License
