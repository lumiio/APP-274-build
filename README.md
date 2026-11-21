# APP

iOS 上的 App Store 客户端，用 SwiftUI 写，支持搜索、下载、签名和安装包处理。

## 功能

- 商店搜索与地区切换，下载走分段并发，支持暂停、续传
- 本地 IPA 导入、重签名、签名历史
- 安装包解包与二进制处理，带进度日志
- 多语言界面（默认中英，可切换）

## 编译

需要 macOS + Xcode 15 以上，在仓库根目录执行：

```sh
make
```

产物是根目录下的 `APP.ipa`（未签名）。CI 使用 [.github/workflows/ios.yml](.github/workflows/ios.yml)，在 macOS 15 上跑同样的 `make`。

## 预览

| | | |
|:--:|:--:|:--:|
| ![](./X/1.PNG) | ![](./X/2.PNG) | ![](./X/3.PNG) |
| ![](./X/4.PNG) | ![](./X/5.PNG) | ![](./X/6.PNG) |

## 许可证

[Unlicense](https://unlicense.org/)。问题反馈请开 issue，或联系 pxx917144686。
