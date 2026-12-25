# 第三版最终复评：参考资料与开源依据

> 云端阅读说明：方案文件和行号对应[固定第三版](https://github.com/dengxianghua888-ops/jianji-agent-claude-review/tree/c7727ea66c81f6ec407a76e291f5add5ce390c82/claude-review/%E6%96%B9%E6%A1%88-20261115)；产品源码/本机回执路径是证据标识，未随报告上传。最终优先级以[全量深度评估](../%E5%85%A8%E9%87%8F%E6%B7%B1%E5%BA%A6%E8%AF%84%E4%BC%B0.md)为准。

2026-11-17。方案固定 `c7727ea66c81f6ec407a76e291f5add5ce390c82`；资料库本轮远端 `main=2f11c2f33f8bfadce9e1742d9a11fbe4da762233`，与第三版使用版本一致。全文复核 01、08、附录 C/F、13，交叉读 00、02、05、06、07、附录 D；读资料库决策摘要、附录 C 全部七份入口/专题、Release 文本入口和影述清单，抽核 Classic/WeftCut、CutVoke 第二轮、ChatCut 原实验报告。没有重新运行第三方软件或付费接口，不宣称复审了整个资料库所有源码和样本。

## 1. 可保留的结论

- 保留现用编辑底座、只借 CutVoke 的事务和恢复设计，当前依据足够。历史试验中的“下一轮继续接入”属于旧建议，最新 DECISIONS 已决定停止；不应据旧报告重新开一条后台接入线。
- 三款延迟落盘反例与 CutVoke 事务写盘已经分开。合成短片/单轨长片、普通 GUI、无窗口工程链和真实内容质量的证据边界也已基本保留。
- 附录 C 的公开资料与关键文本确实可读；不能再派一次“全文搬入仓库”。账号、目标版本交互、同机转写对齐、成片质量仍需实际验证。
- 生成服务按模型和渠道列能力、价格与标识，用户账号可用性及实际扣费仍待测，第三版没有把公开接口资料升级为已接入。
- 视觉来源、字体和模型许可需要按具体文件及权重核定；资料库只核公开声明，未下载素材。第三版来源检查与逐项分发记录的安排可保留。
- 不应将“改成开源”当作可直接搬入全部影述材料的授权。影述 LICENSES 已说明只有特定子集沿用 MIT，整库未设统一许可证；第三版已列来源检查，本轮不另选许可证。

依据：[决策摘要](https://github.com/dengxianghua888-ops/editing-agent-research-library/blob/2f11c2f33f8bfadce9e1742d9a11fbe4da762233/DECISIONS.md)、[研究补齐入口](https://github.com/dengxianghua888-ops/editing-agent-research-library/blob/2f11c2f33f8bfadce9e1742d9a11fbe4da762233/library-sync/followups/20261117-appendix-c/README.md)、[CutVoke 隔离第二轮](https://github.com/dengxianghua888-ops/editing-agent-research-library/blob/2f11c2f33f8bfadce9e1742d9a11fbe4da762233/reports/cutvoke-main-remediation-20261116.md)、[ChatCut 实测范围](https://github.com/dengxianghua888-ops/editing-agent-research-library/blob/2f11c2f33f8bfadce9e1742d9a11fbe4da762233/reports/chatcut-0915-deep.md)、[影述许可](https://github.com/dengxianghua888-ops/reel-scribe/blob/1ee48aec5a4baea99c870e25b1ef053e6a2c79f4/LICENSES.md)。

## 2. 必须纠正的用途映射（P2）

位置：[附录D-影述接入对照表.md:91](https://github.com/dengxianghua888-ops/jianji-agent-claude-review/blob/c7727ea66c81f6ec407a76e291f5add5ce390c82/claude-review/%E6%96%B9%E6%A1%88-20261115/%E9%99%84%E5%BD%95D-%E5%BD%B1%E8%BF%B0%E6%8E%A5%E5%85%A5%E5%AF%B9%E7%85%A7%E8%A1%A8.md#L91)；[附录F-资料库第二轮任务稿.md:33](https://github.com/dengxianghua888-ops/jianji-agent-claude-review/blob/c7727ea66c81f6ec407a76e291f5add5ce390c82/claude-review/%E6%96%B9%E6%A1%88-20261115/%E9%99%84%E5%BD%95F-%E8%B5%84%E6%96%99%E5%BA%93%E7%AC%AC%E4%BA%8C%E8%BD%AE%E4%BB%BB%E5%8A%A1%E7%A8%BF.md#L33)；08 第 8 节和 13 第 5 节的简写随之同步。

第三版把影述“结果预览、修改影响、共享时间线”三份新规范共同指向“建议审阅、部分采用、撤回”。本轮直接读固定原文，三者的实际用途不同：

| 文件 | 原文实现/合同的用途 | 本项目可以借什么；不能据此认定什么 |
|---|---|---|
| result-preview-contract.md | 把教程后段结果的源片段前置，并加“非当前操作已成功”和回到原流程标签；首版只支持原片段 1×，本操作不渲染、不提交 Work | 借来源、时间映射、范围和标签规则；不是通用建议 A/B 预览组件 |
| revision-impact-contract.md | 比较两份完整文档的只读影响规划，给出需重算阶段及 QA 失效；不提交、不授权缓存复用 | 借依赖范围和旧 QA 失效规则；不是部分采用已经可执行的证明 |
| shared-timeline-contract.md | 同一锁定批次、同一 Work 版本内复用已验证的渲染中间产物；每个接收方重跑混音/合成/字幕，QA 不继承 | 借缓存身份和依赖验证；不是人和 Agent 共编、多人共享工程或选择性撤回合同 |

原文：[结果预览](https://github.com/dengxianghua888-ops/reel-scribe/blob/1ee48aec5a4baea99c870e25b1ef053e6a2c79f4/contracts/result-preview-contract.md)、[修改影响](https://github.com/dengxianghua888-ops/reel-scribe/blob/1ee48aec5a4baea99c870e25b1ef053e6a2c79f4/contracts/revision-impact-contract.md)、[同批渲染复用](https://github.com/dengxianghua888-ops/reel-scribe/blob/1ee48aec5a4baea99c870e25b1ef053e6a2c79f4/contracts/shared-timeline-contract.md)。

**最小修订**：附录 D/F 改为按上表分类。建议审阅仍由本项目的编辑会话、修改组和补偿命令承担；只把原文能支持的约束迁入。附录 F 的任务可以继续比较版本差异，但不预设三个文件都实现审阅要求。

资料库清单已固定影述 SHA 为 `1ee48aec5a4baea99c870e25b1ef053e6a2c79f4`，无需重新发现。影述本轮远端头为 `288521b9cf05997764581b4de21458a05a2d0b27`；本轮将三份合同及 LICENSES 分别读回，新旧四个 Git blob 均相同。可以以资料库固定版作为本次比较基线，移植时再锁定实际采用版本；不能写“始终跟随 latest”而不给任务固定输入。

## 3. 中文转写的排序应降为候选理由（P3）

位置：[05-技术方案.md:172](https://github.com/dengxianghua888-ops/jianji-agent-claude-review/blob/c7727ea66c81f6ec407a76e291f5add5ce390c82/claude-review/%E6%96%B9%E6%A1%88-20261115/05-%E6%8A%80%E6%9C%AF%E6%96%B9%E6%A1%88.md#L172) 第 F 节第 5 条。“FireRed 最低、SenseVoice 在 Apple 上最快、Whisper 最高”比资料库证据更强。原报告把准确率按论文分组，速度来自不同芯片、推理实现、模型、长短素材及是否计入对齐的不同测试。

[原始汇总](https://github.com/dengxianghua888-ops/editing-agent-research-library/blob/2f11c2f33f8bfadce9e1742d9a11fbe4da762233/library-sync/followups/20261117-appendix-c/chinese-asr.md)明确“无法据此确定默认模型”。同一篇论文中的组内差异可以引用；跨报告统一排名不成立。第三版已经保留同机实测，故不升为路线问题。

**最小修订**：写“FireRedASR2-AED 作为中文识别与字级对齐候选，SenseVoiceSmall 作为速度候选，Whisper 作为现有基线；Fun-ASR 的对齐取决于固定渠道和权重”。评测保留同机、同素材、同对齐设置及接点听审，不凭公开排名删候选或承诺速度。

## 4. 开源调查的已知、未知与时间

附录 F 第 3 行统一排到“阶段二开始前”，但任务 1 的合成器来源、FFmpeg 编码能力与分发材料会影响阶段零盘点和阶段一安装包，需拆截止时间。技术线已单列这一 P2，本报告不重复计数。

本轮读取 npm 官方 `opencut-wasm@0.2.10` 版本元数据：声明 license=MIT、repository=`opencut/opencut`、gitHead=`56ca09692a308b22455420d11376ff8d41244c47`。这只回答“包声明是什么”，不证明包内完整许可、对应 Rust 源码可取得或能重建。npm 网页返回 403；改从官方 registry 读取 JSON，未下载二进制。版本元数据记录在本地 evidence/opencut-wasm-registry.json。[官方版本元数据](https://registry.npmjs.org/opencut-wasm/0.2.10)。

FFmpeg 官方说明区分 LGPL 主体、启用 GPL 部分以及实际链接/分发材料，LGPL 路线也有相关要求。“不开 --enable-gpl”或根目录另加许可证，不能独立证明完整安装包的分发条件已满足。第三版保留专业核对的边界即可；本轮不做产品许可结论。[FFmpeg 官方许可说明](https://www.ffmpeg.org/legal.html)。

应先查影响当前依赖选择的事实，再在实际分发前核对应版本与材料。Windows 证书价格、全部硬件编码路径、全部模型分发资料不应反过来阻止当前 Mac 阶段零准备。本轮没有把附录 F 四项全部执行完，也没有把“补齐结果”填成完成。

## 5. 其他不需要重新立项的提醒

- 08 已将前半标为历史盘点，00/01 的旧调研限制可以加一行指向 08 第 8 节；不必重复重做已经完成的公开资料补齐。
- “静态存在”“已运行”“产品可用”“质量达标”继续分开。原 WeftCut/Classic 的不同导出设置和计时方法不能排速度榜，原报告的限定仍有效。
- 资料库是可选依据，不是待办总表。先用真实口播验证选定的少量方法；580 张卡和九格候选不需要全部移植或全部验收才能推进。

