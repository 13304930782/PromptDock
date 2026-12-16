# PromptDock 私有 CloudKit 库发布清单

以下是维护者操作，仓库中的文件不会自动配置 Apple 账号或部署结构。请先确认目标团队和容器，勿重置开发环境。

## 首次配置和发布

1. 在 Apple Developer 的 Certificates, Identifiers & Profiles 中确认 iOS 和 macOS 主应用的 App ID 均启用 iCloud（CloudKit），并关联**同一个**容器 `iCloud.com.banghequ.PromptDock`。刷新描述文件，检查实际签名的 `com.apple.developer.icloud-services` 含 `CloudKit`、`com.apple.developer.icloud-container-identifiers` 含该容器，并确认 `com.apple.developer.icloud-container-environment` 两端一致。开发与生产数据互不可见。
2. 打开 [CloudKit Console](https://icloud.developer.apple.com/) → **CloudKit Database**，选择上述团队、容器、**Development**。在 **Schema → Record Types** 用 `+` 创建 `PDLibrary`，添加字段 `payload`，类型选 **Asset**（单值，不是列表、Bytes 或 String），保存。系统字段由 Apple 管理；不需要索引、公共库授权、自定义区域、订阅、API Token 或预填记录。若类型已存在，核对大小写与字段类型；不一致时先停下评估迁移。
3. 也可用同目录的 [PDLibrary.ckdb](PDLibrary.ckdb) 代替手工建表。它按 Apple 的 [CloudKit Schema Language](https://developer.apple.com/documentation/cloudkit/integrating-a-text-based-schema-into-your-workflow) 编写，仅包含本功能的类型，不是增量补丁。先在装有 Xcode 的 Mac 查看当前工具的验证与导入参数：

   ```sh
   xcrun cktool validate-schema --help
   xcrun cktool import-schema --help
   ```

   仅针对空白开发架构使用该文件作为完整输入；已有架构应先导出，保留所有其他类型、权限和索引，只合并 `RECORD TYPE PDLibrary (...)` 声明，验证通过再导入 **Development**。不要用本文件覆盖已有架构。文件尚未在实际容器中验证。
4. 两台开发签名真机登录同一测试 iCloud 账号，各自明确开启同步后，用非敏感样本验证首次建库、跨端读取、离线编辑后合并、并发冲突和退出/换号。另一个账号不能看到之前账号的内容。确认关闭同步时不发起请求。
5. 在 **CloudKit Database** 选定同一容器，左栏点 **Deploy Schema Changes**，逐项检查所有待发布差异，确认没有其他未批准改动后点 **Deploy**。在 **Production → Schema → Record Types** 复核 `PDLibrary.payload: Asset`。部署只复制结构，不复制开发记录；生产类型、字段发布后不能随意删除或改型。详情见 [Apple 部署说明](https://developer.apple.com/documentation/cloudkit/deploying-an-icloud-container-s-schema)。
6. TestFlight / App Store 使用生产环境。发布前在两台使用 **Production** 签名的设备上重复第 4 步，不能用开发库的记录判定生产同步成功。

## 协议与限制

- 只有用户主动授权后才调用传输层。只访问当前用户的 `privateCloudDatabase` 默认区域。每个账号一条记录，名称为 `PDLibrary-` 加容器内用户记录名 UTF-8 的 SHA-256 小写十六进制摘要。摘要用于分区，不是密钥。`payload` 是完整 `CloudLibrary` 的 JSON 文件，使用 [CKAsset](https://developer.apple.com/documentation/cloudkit/ckasset) 传输，没有额外的应用层加密；用户写进模板的秘密也可能同步。
- 每次同步串行调用同一实例的 `read` 和一次条件 `write`；仅 `unknownItem` 代表尚未建库。冲突 `serverRecordChanged` 要重新读取、合并再写。账号变动使旧读取失效并尝试取消写入；调用方也要在退出、换号或关闭同步时取消任务、丢弃旧会话，不能把旧快照交给新账号。取消不能撤回已送达 Apple 的请求，关闭同步也不会删除云端记录。
- 客户端每次读写完整快照，编码后上限 **32 MiB（33,554,432 字节）**，不是 Apple 的服务配额。无分块、增量传输或自动裁剪。读取上限在 CloudKit 下载到暂存区之后检查，写入上限在内存编码后检查。文件缺失、为空、超限、解码失败、网络中断、iCloud 空间不足或服务限流均不能当成空库；保留本地数据，排除问题后重新读取。
