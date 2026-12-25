# MacCaption 2

在 Mac 本机把英语或德语课实时转成文字，自动保存成 TXT。声音不上传，也不保存录音。

*MacCaption 2 turns English and German lectures into text live, entirely on your Mac. It listens to the microphone or to system audio, runs Whisper large-v3-turbo on Metal, and saves plain text only. No audio is ever stored or uploaded. The interface is in Chinese.*

## 功能

- **本机识别：** Whisper large-v3-turbo 完整精度模型，用 Metal 加速。
- **两种声音来源：** 麦克风（现场上课），或 Mac 正在播放的声音（网课、录像）。中途可以切换。
- **英语、德语手动切换：** 上课途中也可以换，已经说出来的部分会先按原来的语言识别完。
- **断句：** 只在停顿处切开声音，等后面的话出来，再确认前一句是不是真的说完了。
- **减少漏字和重复：** 每段声音只定稿一次；新增了人声、文字却没变长时，会把那一截单独再识别一次。
- **减少幻觉：** 用 Silero VAD 跳过没人说话的时间，并拦下照念提示词、原地打转和语速不可能的结果。
- **自动保存和恢复：** 每定稿一句就写进 TXT。意外退出后重新打开，可以接着同一个文件记。
- **课程术语表：** 每门课一份，让识别往课程术语上靠，也可以写固定的改错规则。
- **预留翻译接口：** 以后可以接本地的中文翻译模型。

## 需要什么

- Apple 芯片的 Mac，macOS 14.4 或更高
- Apple 命令行工具（不需要安装 Xcode；没有的话，安装脚本会提示）
- 大约 4 GB 可用磁盘空间

## 安装

```bash
git clone https://github.com/zqcgenis/MacCaption.git
cd MacCaption
bash build.command
```

脚本会依次编译、下载模型（约 1.6 GB，来自 [whisper.cpp 的 Hugging Face 页面](https://huggingface.co/ggerganov/whisper.cpp)，下载后校验）、用一段 11 秒的录音自检，最后安装到“应用程序”。中途断网可以重新运行，会接着下载。每一步的输出都会写进 `build.log`。

第一次点“开始”时，macOS 会请求麦克风或系统录音的权限。程序用的是本机临时签名，所以每次重新编译后需要再允许一次。

## 使用

1. 填课程名，或者从“选择”里选一门有术语表的课。
2. 选语言和声音来源，点“开始”（⌘R）。
3. 黑色的字已经定稿并保存；灰色的字还会随着后面的话自动修正。
4. 课间点“暂停”，下课点“结束这节课”。

文字保存在 `~/课堂字幕/课程名_日期_时间.txt`，可以在“显示”菜单里更改位置。关掉窗口会继续记录，退出程序才会停止。记录期间 Mac 不会因为没人操作而睡眠，但合上盖子仍会睡眠。

## 术语表

点“编辑术语表”会打开 `~/课堂字幕/术语表/课程名.txt`：

```
# 一行一个术语，大约 40 个以内效果最好
gradient descent
finite automaton
# 总是听错的词，可以写固定的改错规则
grade in descent => gradient descent
```

## 它怎么工作

```
麦克风 / 系统声音 → 16 kHz 单声道 → Silero VAD → 在停顿处切分 → Whisper → 检查 → TXT
```

声音只在内存里停留几十秒。遇到停顿时，程序把还没定稿的部分整体识别一次，记成一个检查点；到下一个停顿时，带着后面的话再识别一次。如果检查点的位置仍然是句号，说明那句话真的说完了，就定稿并丢掉那段声音；否则继续留着。单次识别最长约 26 秒，同一时间只有一次识别在进行，所以延迟不会随时间累积。

| 位置 | 内容 |
| --- | --- |
| `Sources/Core` | 识别、断句、文稿和保存，不依赖界面，可以单独测试 |
| `Sources/App` | 声音输入和界面 |
| `Vendor` | whisper.cpp v1.9.6 官方源码的必要部分和编译规则 |
| `Tests` | 测试 |
| `legacy/1.4.0` | 旧版源码：读取系统实时字幕窗口 |

## 接入本地翻译

实现 `Sources/Core/Translation.swift` 里的 `ParagraphTranslator`，在 `LectureRecorder` 初始化时赋给 `keeper.translator`。之后每写完一段就会请求一次翻译，译文会显示在原文下面，也会写进 TXT。翻译失败不影响原文。

## 测试

```bash
bash Tests/run.sh                                  # 核心逻辑，包括模拟连续 3 小时的课
bash Tests/audio.sh 模型.bin 录音.wav en 术语表.txt    # 用自己的 16 kHz WAV 走一遍完整流程
```

## 已知的限制

- 自动识别会有错，尤其是人名、公式和口音较重的地方。重要内容请对照课件。
- 不区分说话人，也不适合一句话里混用两种语言。
- 离老师太远或教室回声很重时，准确率会明显下降。
- 合盖或进入睡眠时会停止收音，醒来后自动接上，中间的内容无法找回。

## 隐私和录音规定

识别完全在本机进行，只有下载模型时需要联网。程序不会把声音写到硬盘。不过各地对课堂录音和自动转写的规定不同，使用前请先征得老师同意。

## 使用的开源项目

- [whisper.cpp](https://github.com/ggml-org/whisper.cpp) 和 ggml，MIT 许可，见 `Vendor/whisper.cpp/LICENSE`
- [Whisper](https://github.com/openai/whisper) 模型，MIT 许可
- [Silero VAD](https://github.com/snakers4/silero-vad) 模型，MIT 许可
- 自检录音来自 whisper.cpp 的示例，是约翰·肯尼迪 1961 年就职演说的片段，属于公有领域
