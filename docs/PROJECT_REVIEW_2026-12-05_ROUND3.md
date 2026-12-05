# ChatAnyWhere 第三轮复审与优化计划

2026 年 12 月 5 日。复审基线为 `main` 的 `050af5c` 加上当前工作区两轮修改。本文按用户从选择模型、发送消息到找回历史的操作流程，复核上一轮修复及仍可触发的问题。[上一轮复审与验收目标](PROJECT_REVIEW_2026-12-05_FOLLOWUP.md)

**建议先改发送时的日志，再修模型选择和备份恢复。** 当前发送流程会把可读的对话原文传给 HiLog。同一模型名出现在两个服务商时，重启或切换角色可能改变下一次请求的目的地。备份导出已能发现读取不全，但恢复端仍可能把残缺历史显示为成功。这三项都会影响用户对聊天内容去向或完整性的判断。

## 验证范围

- **回归与构建**　重新运行 `pwsh -NoProfile -File tools/logic-tests/run.ps1`，41 个文件、573 项检查通过，0 失败、0 跳过。运行 `pwsh -NoProfile -File tools/build.ps1`，签名阶段报 `11014003 Init keystore failed`，脚本回退后的未签名 HAP 构建成功。[逻辑回归入口](../tools/logic-tests/run.ps1) · [构建入口](../tools/build.ps1)
- **异常路径**　在本地执行当前源码中的方法，用合成文本、内存 SQLite、文件和网络回调替身验证下述六个问题。归档样本从解压后的文件清单开始，流式样本从传输层回调开始。下文的节点数和调用次数均为实测，不能据此推算设备耗时。
- **设备与服务商**　本轮 `hdc list targets` 返回空。设备侧现有 4 条业务用例，覆盖重开后恢复分支、两种事务回滚及附件字节迁移。已有测试包日志显示打包后签名失败。真机数据库、折叠屏交互、读屏和真实厂商请求仍待验证。[设备侧业务用例](../chat/src/ohosTest/ets/test/ConversationRepository.test.ets#L31)

## 五个维度的现状

### 基础逻辑

追加消息与更新分支指针已能一起回滚。删除后台会话时，前台回答可以继续生成。缓存过期也已改用上一次模型回答的时间，上述三项均有回归用例。[分支事务](../tools/logic-tests/cases/24-conversation-consistency.test.mjs#L272) · [后台删除](../tools/logic-tests/cases/24-conversation-consistency.test.mjs#L327) · [缓存过期](../tools/logic-tests/cases/24-conversation-consistency.test.mjs#L407)

**P1 · 模型选择。** 在 A、B 两个服务商注册相同的 `modelId` 并选 B。分别执行启动时恢复模型、应用指定 B 的角色、应用“跟随当前模型”的角色，三条路径都解析成了 A。设置已保存服务商 ID 和模型 ID，但这些读取路径只按模型名取首个匹配项。用户若继续发送，历史可能交给另一服务商。本次验证止于请求前的配置选择。[设置保存与恢复](../chat/src/main/ets/app/AppServices.ets#L249) · [角色模型选择](../chat/src/main/ets/model/runtime/SettingsController.ets#L152) · [目录的双字段查询](../packages/core_protocol/src/main/ets/ModelCatalog.ets#L100)

### 代码健壮性

数据库游标在读取途中失败时，残缺历史不会进入完整缓存，聊天页提供“重试读取”。[中断读取回归](../tools/logic-tests/cases/24-conversation-consistency.test.mjs#L185) · [重试入口](../chat/src/main/ets/pages/ChatPage.ets#L1890)

**P0 · 对话原文进入发送日志。** 在请求体的用户消息和系统提示中分别放入唯一短句，通过真实日志方法截取传给 HiLog 的参数。两句都出现在标为 `%{public}s` 的正文参数中，样本附件的 Base64 已被替换。截断和替换长串仍会保留普通文本。这里确认的是应用传给日志接口的内容，设备上的留存时间和读取范围尚未测量。[发送入口](../packages/core_protocol/src/main/ets/ProtocolLayerFactory.ets#L149) · [日志调用](../packages/core_protocol/src/main/ets/ProtocolLayerFactory.ets#L199) · [正文处理](../packages/core_protocol/src/main/ets/util/RequestLog.ets#L96)

**P1 · 连接结束会被当作回答完成。** 对 OpenAI 兼容协议分别输入空响应、仅一帧文字“半句”、文字加 `[DONE]`。三组都触发 1 次完成回调、0 次错误回调，只有第三组产生协议完成事件。若服务端提前结束响应且传输层发出正常结束通知，运行时会走保存最终回答的路径。截短的文字看起来像完整答复，空助手节点则在页面上占零高度。[传输层结束通知](../packages/core_protocol/src/main/ets/impl/RcpStreamClient.ets#L355) · [协议收尾](../packages/core_protocol/src/main/ets/ProtocolLayerFactory.ets#L158) · [最终回答保存](../chat/src/main/ets/model/runtime/StreamTurnExecutor.ets#L229) · [空回答显示](../chat/src/main/ets/pages/ChatPage.ets#L1356)

### 功能完整性

全量导出的回归覆盖 10,001 段会话，节点数不符会中止导出。新归档的图片和 PDF 字节可在文件替身中恢复并改写路径，旧归档缺图时仍可继续纯文字追问。[全量导出](../tools/logic-tests/cases/24-conversation-consistency.test.mjs#L221) · [缺图续聊](../tools/logic-tests/cases/24-conversation-consistency.test.mjs#L339) · [附件往返](../tools/logic-tests/cases/24-conversation-consistency.test.mjs#L367)

**P1 · 原生归档缺会话、缺节点时可能报告成功。** 清单声明 A 有 2 个节点、B 有 1 个节点。模拟解压后仅留下 A 的第一行完整 JSON，整个 B 文件缺失。实际只写入 A 的 1 个节点，返回跳过 0 项、警告 0 条。设置页据此显示“导入 1 段，跳过 0 项”。原因是导入只遍历找到的文件，并以实际解析行数覆盖节点总数。已有单会话事务能处理写入失败，这个缺口发生在决定哪些数据应当写入时。[文件遍历](../packages/core_model/src/main/ets/impl/SessionExporter.ets#L261) · [节点计数](../packages/core_model/src/main/ets/impl/SessionExporter.ets#L480) · [结果显示](../chat/src/main/ets/components/SettingsDataView.ets#L239)

### UX 易用性

搜索结果已带会话标题、时间和读屏文本。编辑历史提问后取消，可以取回先前草稿的文字和附件。分支箭头已有 44 vp 点击区域、动作名称和分支序号。[搜索结果](../chat/src/main/ets/components/SessionDrawer.ets#L418) · [草稿恢复](../tools/logic-tests/cases/24-conversation-consistency.test.mjs#L442) · [分支操作](../chat/src/main/ets/pages/ChatPage.ets#L1215)

**P2 · 点中记忆摘要后看不到命中内容。** 只在内部摘要写入一个关键词，SQLite 正文检索返回该摘要。打开结果后，分支选择被更新为摘要节点，但聊天列表只显示原提问和回答。界面找不到目标就滚到底部。另用 500 层无分叉历史打开末条消息，记录到 500 次 `switchBranch` 调用。此前修复的列表分支刷新在 100 条和 500 条回答下都只读取一次轨迹，搜索跳转仍有独立的逐层开销。[检索文本](../packages/core_model/src/main/ets/util/NodeCodec.ets#L124) · [可见路径](../packages/core_model/src/main/ets/util/TrajectoryLogic.ets#L158) · [逐层切换](../chat/src/main/ets/model/runtime/SessionController.ets#L310) · [页面定位](../chat/src/main/ets/pages/ChatPage.ets#L573) · [列表刷新回归](../tools/logic-tests/cases/24-conversation-consistency.test.mjs#L424)

### 用户体验

**P2 · 上一段会话的错误可能残留，新一轮的相同错误可能被隐藏。** 让 A 带有附件读取失败和附件节点标识，再执行新建会话。快照已切到 B，仍保留 A 的错误码、附件节点标识和提示。用户点“知道了”后，页面会记住被关闭的错误文案。同一页面再次发生相同错误时，显示条件仍为假。“检查密钥”和“重选附件”都在这条提示里，用户可能同时失去恢复入口。[新建会话](../chat/src/main/ets/model/runtime/SessionController.ets#L171) · [错误操作与关闭](../chat/src/main/ets/pages/ChatPage.ets#L1851) · [显示条件](../chat/src/main/ets/pages/ChatPage.ets#L1966)

## 下一步优化计划与验收

| 顺序 | 建议修改 | 验收条件 |
| --- | --- | --- |
| 第一批 · P0 日志 | 去掉常规发送日志中的请求体，只记录排障需要的协议、大小、耗时和错误码。 | 给三类协议各发送一份含合成用户消息、系统提示、工具参数及附件的样本。捕获日志参数，四类内容均不出现，仍能按协议和错误码定位失败。 |
| 第二批 · P1 模型选择 | 设置页、启动恢复、角色和请求准备共用服务商 ID 与模型 ID。旧设置只有模型名时，唯一匹配可迁移，多义或原服务商已移除时提示重选。 | A、B 同名且选 B，调换目录顺序并重启，固定角色与跟随角色仍选择 B。用请求替身确认目标地址属于 B。移除 B 后界面提示重选。 |
| 第二批 · P1 备份恢复 | 按原生清单逐段核对会话文件及有效节点数，提交前列出差异。结果页分别给出完整、残缺和缺失会话。保留旧格式导入入口。 | 上述样本应报告 A 为 1/2、B 文件缺失，完整恢复数为 0。另测合法空会话、无清单旧包和一段完好一段损坏的混合包。仅重试失败段后，已成功会话不重复。 |
| 第二批 · P1 流式收尾 | 各适配器识别本协议的结束信号，运行时区分完整、用户停止和意外中断。保留可见的半段文字并提供重试。 | 空流无空助手节点，截断流标记中断且可重试，主动停止保留已生成文字。三类协议的正常结束、兼容端点有效的结束原因，以及合法工具调用轮次都能完成。 |
| 第三批 · P2 搜索与错误反馈 | 为摘要命中打开可见的记忆详情。普通命中仅更新确实变化的分支指针。错误操作绑定会话和本次失败事件。 | 摘要关键词能在落点看到。当前路径 500 层跳转产生 0 次分支写入，跨分支后重开仍停在正确分支。A 失败后新建 B，B 无旧提示。在 B 关闭一次错误再触发同一错误，恢复操作重新出现。 |

**真机验收安排。** 签名可用后，在空沙箱运行 4 条设备业务用例，从系统文件选择器导入带图和 PDF 的备份，核对附件并继续对话。用三类协议分别验证发送、停止、截断和重试，给 PDF 放入仅正文可见的短句核对识别结果。外屏和展开态各完成一次带键盘的输入、读屏切分支及长历史搜索，记录设备、落点、耗时和读屏播报。上一轮待验的局域网配对过期也应在设备上走通。建议在 P0、P1 和上述设备场景均有通过记录后扩大内测。[设备测试清单](../chat/src/ohosTest/ets/test/ConversationRepository.test.ets) · [上一轮设备验收范围](PROJECT_REVIEW_2026-12-05_FOLLOWUP.md)
