# uni-app 与小程序陷阱

示例用 uni-app（Vue 3）。原生小程序把 `uni` 换成 `wx`，生命周期写在 `Page` 里。

## 框架返回的数组只读

`getCurrentPages()` 返回的可能就是页面栈的引用，`pop()`、`splice()`、`shift()` 会破坏页面栈。

```ts
// 错误：删掉了栈顶页面
const currentPage = getCurrentPages().pop()

// 正确：只按下标读取
const pages = getCurrentPages()
const currentPage = pages[pages.length - 1]
```

## 解析成功后才清理 Storage

先删再解析，或在 `finally` 里删，解析失败时数据已经没了，用户无法重试。

```ts
const raw = uni.getStorageSync('order_confirm_items')
let items: OrderItem[]
try {
  items = JSON.parse(raw)
} catch {
  uni.showToast({ title: '数据异常，请返回重试', icon: 'none' })
  return
}
uni.removeStorageSync('order_confirm_items')
```

## 首次进入重复请求

页面首次加载时 `onLoad`、`onShow`、`onMounted` 都会触发，数据加载写在两处就会请求两次。

| 钩子 | 用途 | 触发时机 |
|------|------|---------|
| `onLoad` | 接收页面参数 | 创建时一次 |
| `onShow` | 需要随返回刷新的数据 | 首次显示，以及每次从子页面或后台回来 |
| `onMounted` | 一次性初始化、取节点信息 | 创建时一次 |

- 需要返回刷新的数据只放 `onShow`，不需要的只放 `onLoad`。
- 从选图、预览图、支付回来也会触发 `onShow`。在这里重置分页列表，用户的滚动位置和未提交的输入会丢失。只在数据确实变化时刷新，可用事件或标记通知。
- 页面隐藏后定时器仍可能运行，在 `onHide` 停止、`onShow` 恢复、`onUnload` 清理。
- `onLoad`、`onShow` 从 `@dcloudio/uni-app` 导入，只在页面组件生效，普通子组件里不触发页面的 `onShow`。

## 前端校验镜像后端约束

只检查「是否售罄」不够，用户选的数量也要校验，否则要等请求返回才看到错误。

```ts
function validateQuantity(quantity: number, stock: number): string | null {
  if (stock <= 0) return '商品已售罄'
  if (!Number.isInteger(quantity) || quantity < 1) return '数量至少为 1'
  if (quantity > stock) return `库存不足，剩余 ${stock} 件`
  return null
}
```

前端校验改善体验，后端校验保证正确，两者都不能省。

## 请求

- `uni.request` 的 `success` 只表示收到了响应，HTTP 404、500 也会进入。封装时同时判断 `statusCode` 和业务码。
- 请求域名要在小程序后台配置为合法域名。开发工具里关闭校验能通，真机会失败。
- 支付、下单等按钮同样要防连点；支付结果以后端查询为准，不以前端回调为准。

## 页面跳转与传参

- URL 参数都是字符串，含中文、`&`、`=` 时先 `encodeURIComponent`，接收端再解码。大对象不要拼进 URL，用 `eventChannel`、store 或 Storage。
- 微信小程序页面栈最多 10 层，超过后 `navigateTo` 失败。列表与详情反复跳转时用 `redirectTo`。
- tabBar 页面只能用 `switchTab`，且不能带参数。

## 平台差异

- 小程序没有 DOM 和 `window`，依赖它们的 npm 包不能用。取节点信息用 `uni.createSelectorQuery()`，在自定义组件里要 `.in(instance)`。
- 富文本用 `rich-text`，内容同样要由可信来源提供或先清洗。
- iOS 较旧的系统不能解析 `new Date('2026-01-01 08:00:00')`，得到 `Invalid Date`。用 `2026/01/01 08:00:00`、带 `T` 的 ISO 格式，或时间戳。
- 条件编译 `#ifdef MP-WEIXIN` 写在注释里，格式化工具或误删注释会改变行为。
- 底部固定按钮要留安全区：`padding-bottom: env(safe-area-inset-bottom)`。
- 微信小程序主包和单个分包各不超过 2 MB，总量不超过 30 MB（服务商代开发 20 MB）。图片放 CDN，非 tabBar 页面放分包。

开发者工具通过不代表真机可用，登录、支付、分享、键盘遮挡、iOS 日期都要在真机上确认。
