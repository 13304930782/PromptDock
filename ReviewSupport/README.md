# 源码快照与旧版测试资料

本分支保留对应版本的全部原文件，另附此目录。以根目录的两个 Xcode 工程为准，不要把历史测试资料引入正式目标。网站及服务端是该版本随附源码，不表示线上部署状态。仓库无本地历史、私人配置、签名凭据、数据库或构建缓存。Xcode 真机签名及服务端环境变量另配；只用模拟数据，不要打开真实 iCloud、导入个人资料或在日常设备运行。

旧版测试资料：e6e0394、6d189c8 是 portable-exchange.sh 的两个输入子集，88e3bac 是 daily-release-check.py --negative 所用旧文件。因原脚本以旧提交号寻址，使用独立副本时在仓库根目录执行以下命令生成适配脚本，原文件不改。仅限一次性测试环境。

```sh
python3 - <<'PY'
from pathlib import Path
p=Path('SyncCore/Tools/portable-exchange.sh')
s=p.read_text().replace('git archive --format=tar.gz "$1"','tar -czf - -C "ReviewSupport/$(printf %.7s "$1")"')
p.with_name('snapshot-exchange.sh').write_text(s)
p=Path('SyncCore/Tools/daily-release-check.py')
s=p.read_text().replace("subprocess.check_output(['git','show','88e3bac:Mobile/CloudCoordinator.swift'],cwd=root)","(root/'ReviewSupport/88e3bac/Mobile/CloudCoordinator.swift').read_bytes()")
p.with_name('snapshot-release-check.py').write_text(s)
PY
```

仅在隔离实验分支，根目录 oldsrc 已按升级测试脚本要求提供 8af6159 的 Mobile、PromptDock 和 SyncCore 原文件。跳过 git archive 准备步骤。部分自动化脚本需要 AirBuild 构建环境；普通 Xcode 构建不依赖这些脚本。实验分支不是可直接打开真实同步的发布版。
