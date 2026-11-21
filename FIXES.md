# 修复记录（2.7.4 → 本地修改）

## 已修复的真实缺陷
1. MachOScanner 对 FAT_CIGAM_64 的判断常量写错（0xBEBAFECA），且按 fat_arch 的 20 字节布局读取 fat_arch_64；fat 包永远扫不到加密信息。已按 32/20 字节分别解析并只取 arm64 切片。
2. 切片 magic 被二次 byteSwapped，导致 fat 包每个切片都被 continue 掉。改为按小端直接比较。
3. FastZipArchive 找 EOCD 时从窗口头部往后扫，取到的是第一个而不是最后一个，且不校验注释长度；注释里出现 PK\x05\x06 就会解析到错误记录。改为从尾部倒序查找 + 注释长度自洽校验。
4. FastZipArchive 完全不支持 ZIP64：>4GB 的 IPA 会得到 0xFFFFFFFF 的目录偏移，readCentralDirectory 抛错，导入直接失败。已补 EOCD64 locator、EOCD64 记录与 0x0001 扩展字段解析。
5. FastZipArchive 写包时 UInt32(truncatingIfNeeded:) 静默截断 4GB 以上条目与超长文件名；现在直接报错，不产出坏包。
6. SAPSigner 的阶段文案是一条拿本地化后的标题去比较本地化 key 的三元表达式，永远为假，进度卡在“准备本地环境”。改为 index 1/2 映射，并在页面加载完成、发起签名时主动更新阶段。
7. DecryptInbox 图标只认 appicon*.png，大量应用（Icon-60@2x.png / CFBundleIcons 指定名）没有图标。现按 Info.plist 的 CFBundleIcons/CFBundleIconFile 匹配。
8. DecryptService.analyze 是空壳，永远返回 pending + 0 计数；现在真正扫描 Mach-O 并回填包名、bundle id、二进制数、加密数。
9. UnifiedDownloadManager.relativePath 用 hasPrefix(docsPath) 判断，DocumentsOld/ 之类的同前缀目录会被错当文档目录。改为带分隔符比较。
10. 删除 AppStoreDownloadManager 里多处空 else 分支。

## AI 味清理
- README 重写：去掉“大白话”“社区的核心精神”、彩色字体、重复的 HTML flex 截图墙，改成功能/编译/预览/许可四段。
- 32 个语言文件里的 ✅/❌/👉 以及中文的 👌 全部去掉，改回普通文案。
- 界面里的 👤 / 🎨 文本表情换成 SF Symbols（person.crop.circle / paintpalette.fill）。
- 删除 .DS_Store。

## 验证
GitHub Actions（macos-15，Xcode 26.6）跑完整 `xcodebuild`，构建通过，产出未签名 APP.ipa（见本次交付）。真机行为（脱壳 / 安装 / 签名）仍需设备自测。
