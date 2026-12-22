# 采集模板：剪贴板与粘贴差异

这是预留的采集方法，不是已发生的案例。踩到具体的坑后，按 `case-csdn-paste-list.md` 的结构另写一份 `case-{系统}-{症状}.md`。

## 抓剪贴板

**首选 paste 事件**：编辑器拿到什么，它就显示什么。代码在 SKILL.md 第 3 节。

**主动读取**：在页面上点一下，3 秒内保持焦点在页面里，否则报 `Document is not focused`。只能在 HTTPS 或 localhost 下使用。

```javascript
setTimeout(async () => {
  for (const item of await navigator.clipboard.read()) {
    for (const type of item.types) {
      const blob = await item.getType(type)
      console.log(`[${type}]`, type.startsWith('text/') ? await blob.text() : blob)
    }
  }
}, 3000)
```

浏览器会对 `read()` 返回的 `text/html` 做清理，内容可能和 paste 事件里的不同，两者不一致时以 paste 事件为准。

**操作系统层面**：用来判断是写入时就错了，还是读取时被改了。

```bash
# Linux X11：先列出全部类型，再取 HTML
xclip -selection clipboard -t TARGETS -o
xclip -selection clipboard -t text/html -o

# Linux Wayland
wl-paste --list-types
wl-paste --type text/html

# macOS：输出是十六进制。pbpaste 只支持 txt、rtf、ps，取不到 HTML
osascript -e 'the clipboard as «class HTML»'
```

```powershell
# Windows PowerShell 5.1。PowerShell 7 去掉了 -TextFormatType 参数
Get-Clipboard -TextFormatType Html
```

## 常见差异

| 方向 | 差异 |
|---|---|
| 编辑器取哪种格式 | 有的优先 `text/html`，有的只取 `text/plain`，Markdown 编辑器会把 HTML 再转一次 |
| HTML 来源 | Word、WPS、网页、IM 各自带私有标签和样式；Windows 剪贴板的 HTML 还有一段 `StartFragment` 头 |
| paste 事件与 Clipboard API | 前者同步、内容较完整；后者异步、需要授权、类型更少 |
| 移动端 WebView | 可能不支持 Clipboard API，粘贴的 HTML 会被清理 |
| 样式 | 多数平台丢弃 `<style>` 和 class，只保留部分内联样式 |

## 记录

现象、平台与版本、写入前的 HTML、剪贴板里的 HTML、粘贴后的 DOM。三份 HTML 两两对比，就能确定内容是在哪一步变的。
