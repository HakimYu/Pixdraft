"""从标签对应的中文更新日志生成应用内摘要和 GitHub Release 正文。"""

import argparse
from pathlib import Path


def downloads(repo, tag):
    base = f"https://github.com/{repo}/releases"
    assets = f"{base}/download/{tag}"
    shields = "https://img.shields.io"

    def badge(label, style, name):
        return f"[![{label}]({shields}/badge/{style})]({assets}/Pixdraft-{name})"

    android = "<br>".join([
        badge("通用 APK", "APK-通用-168039?logo=android", "android-universal.apk"),
        badge("ARM64 APK", "APK-ARM64-168039?logo=android", "android-arm64-v8a.apk"),
        badge("ARMv7 APK", "APK-ARMv7-168039?logo=android", "android-armeabi-v7a.apk"),
        badge("x86_64 APK", "APK-x86__64-168039?logo=android", "android-x86_64.apk"),
    ])
    return f"""[![{tag} 下载量]({shields}/github/downloads/{repo}/{tag}/total?label=下载量)]({base}/tag/{tag})

**下载：**

| 系统 | 下载 |
| --- | --- |
| Android | {android} |
| macOS | {badge("通用 DMG", "DMG-Universal-141489?logo=apple", "macos-universal.dmg")} Apple 芯片和 Intel |
| Windows | {badge("x64 安装程序", "EXE-x64-0078D4", "windows-x64-setup.exe")} |
| Linux | {badge("x86_64 DEB", "DEB-x86__64-E95420?logo=ubuntu", "linux-x64.deb")} Ubuntu 24.04 · [GPG 签名]({assets}/Pixdraft-linux-x64.deb.asc) · [公钥]({assets}/Pixdraft-linux-release-public.asc) |
| iOS / iPadOS | {badge("未签名 IPA", "IPA-未签名-141489?logo=apple", "ios-unsigned.ipa")} 需自行签名后安装 |
| Web | {badge("静态站点 ZIP", "ZIP-Web-02569B?logo=flutter", "web.zip")} 解压后部署到静态站点 |

Android 不确定选哪个时，下载通用 APK。macOS 首次打开若被系统拦截，可到「系统设置 → 隐私与安全性」选择「仍要打开」。

[应用更新清单]({assets}/pixdraft-update.json) · [清单签名]({assets}/pixdraft-update.json.sig)"""


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("tag")
    parser.add_argument("out", type=Path)
    parser.add_argument("--repo", default="HakimYu/Pixdraft")
    args = parser.parse_args()
    source = Path(__file__).resolve().parents[1] / "docs/releases" / f"{args.tag}.md"
    summary, _, details = source.read_text(encoding="utf-8").strip().partition("\n\n")
    if not details.strip() or any(c in summary for c in "#*[]`<>"):
        parser.error("请以一段纯文本摘要开头，空一行后填写更新详情。")
    args.out.mkdir(parents=True, exist_ok=True)
    (args.out / "update-notes.txt").write_text(summary, encoding="utf-8")
    body = f"{downloads(args.repo, args.tag)}\n\n{details.strip()}\n"
    (args.out / "release-notes.md").write_text(body, encoding="utf-8")


if __name__ == "__main__":
    main()
