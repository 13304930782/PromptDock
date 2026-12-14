# PromptDock 逐条同步｜隔离验证交接

分支 research/promptdock-syncengine，基于 2641e7c。只供调试；没有改发布入口、正式数据库、开发者权限或签名。不是可安装版。

## 已核对（静态）

- iOS 17 与 Mac Direct 14 的本地 SwiftData 均显式关闭自动镜像。iOS 工程按目录收录 Mobile 与 MobileTests。在临时目录按固定摘要还原 Direct 模板并执行 stage，工程引用且逐字节收录三份新共享文件；调试条件继承 DEBUG 与 PROMPTDOCK_CLOUD_DIRECT。未替换交付包。测试入口目前仅 iOS，不能算 Mac 运行证据。
- 只读查 Apple 两个应用标识，已开 iCloud，未见 Push Notifications；工程未配对应推送签名权限及手机后台 remote-notification。Apple 列明 Developer ID 支持 CloudKit 和推送，不代表现有签名已有权限。接入前需另行授权、检查两端签名及注册；推送仅作变化提示，不保证即时到达。

## 本地验证：16 项全部通过，Mac 独立版调试编译成功

2026-12-14 14:58（上海），项目所有者回传 PD-Check-6044ae3 本地 Codex 核对结果：Xcode 27.2，iOS 27.2 模拟器，16/16 通过、0 失败、0 跳过，Mac Direct Debug 编译成功，源码未修改。手机验证包使用独立标识和空白测试入口，不验证界面。Mac 未运行。云端额度不足，团队未独立复跑；无实测网络流量。不得运行 Apple 示例清区准备步骤。

- EngineOutboxProbeTests（8）：临时磁盘库保存后未入队即重开、旧确认与新修改；明确删除意图和重启后防旧消息复活；账户切换、损坏的进度文件；批次部分成功与环境隔离；千条改一个收藏预期只待发一条，检查样例内容小于 1024 字节，不含网络开销；两份临时库手递 CKRecord，分类迟到、坏记录、重复接收和回改；离线新增立刻删除、重开后收到旧回执；并发正文冲突后重开读取副本、重复投递去重。
- RecordConflictProbeTests（4）：离线删除与并改、正文冲突保留另一份、损坏和身份不符、收藏与正文分开合并。纯合并算法在共同基线下验证并发。另由临时库的接收路径单独验证冲突副本持久化，不宣称所有合并结果已接入。
- LegacyProjectionProbeTests（4）：六类同 UUID、去除默认值及重放，删除历史，非法引用与重复键，旧端迟写。旧快照仅为输入；未见过的键可加入，已见键的不同内容隔离，缺行不推断删除。未做断点落盘、双机同时迁移或跨行冲突处理。

## 不能切换的原因

1. 使用真实 SwiftData 模型、CKSyncEngine 待办类型和非原子批次，但没有启动联网引擎；手递记录不证明自动订阅、调度、重试或后台唤醒。仅测试提示词的逐条落库；没有用全量 reconcile 处理增量。
2. 重开靠扫描提示词，确认时改写本地账本，不适合作为大库常规路径。仅临时库新增本地日志模型，删除与待发删除共用一次 SwiftData 保存，冲突时保留本机编辑并把对端副本写入该日志；提交前注入失败验证回滚。未做正式库升级；撤销、快捷操作、批量及恢复入口仍需验证。还需防同会话乱序和旧服务端版本覆盖，持久化待处理依赖及引擎进度，设计冲突保留期限和取回入口。未确认这些之前不得接入真实数据。
3. 后续仅在获准的开发隔离区验证真实收发、漏推送前台补拉、限流和令牌失效。迁移须先验证可恢复备份、引用、身份、私有字段、旧端迟写与重启；回退停引擎，保留本地新增和待发，不回灌旧库。最后同账号双设备验收不点重试的新增、改删和恢复联网，另测不同账号隔离。未通过不交签名包。

Apple 官方依据：
https://developer.apple.com/documentation/cloudkit/cksyncengine
https://developer.apple.com/documentation/cloudkit/cksyncengine-5sie5/recordzonechangebatch/init(recordstosave:recordidstodelete:atomicbyzone:)
https://developer.apple.com/help/account/reference/supported-capabilities-macos/
https://developer.apple.com/videos/play/wwdc2023/10188/
https://github.com/apple/sample-cloudkit-sync-engine

## 12 月 14 日 16:09 更新（取代前述未联网状态）

手机与 Mac 开发环境签名和推送权限已核验，未替换 TestFlight。首轮把登录事件一概当成换账号停止，是否写入不明，不再使用那一轮。修正后本机九项离线用例通过。所有者回传 MacPair-02（eae41f4）独立开发区四步主动收发 4/4：建区、创建、修改、删除均有云端回执。新库分别收到 initial，重开两库均为 none。重开甲看到修改、重开乙收到明确删除。手动收发不证明自动同步。

Auto 验证入口与 iPhone、Mac Direct 编辑器共用 CloudEditorCommit 保存路径，隔离库单示例，不替换日用同步。Mac 自动建区后，用户断网，使用编辑器保存逻辑新增和编辑，再启动新进程，先核对离线磁盘内容、历史版本及标识，重新联网后核对账号，从本机库恢复唯一待发条目，交给系统调度。只认可明确匹配的保存回执，不主动收发。手机本轮仅编译模拟器入口；实机需要独立获准标识。尚未验证实际编辑界面、手机接收、后台、六类数据、迁移或正式环境。
