# Vue 3：组件、响应式、状态与路由

## 组件约定

- 用 Composition API + `<script setup lang="ts">`，props 与 emits 用类型声明。
- 块内顺序：导入、props 与 emits、store 与 composable、状态、计算属性、watch 与生命周期、方法。项目另有顺序时跟随项目。
- 命名：组件 `UserCard.vue`，composable `useAuth.ts`，store `useUserStore`。可复用组件放 `components/`，页面放 `views/`。
- 新项目 `src/` 下按职责分目录：`api`、`assets`、`components`、`composables`、`layouts`、`router`、`stores`、`types`、`utils`、`views`。已有项目跟随现状，不为对齐这份清单而搬文件。

```ts
// Vue 3.5+：解构并给默认值，保持响应式
const { title, size = 'medium' } = defineProps<{
  title: string
  size?: 'small' | 'medium' | 'large'
}>()

// Vue 3.4 及以下：需要默认值时用 withDefaults，不解构
const props = withDefaults(defineProps<{ title: string; size?: 'small' | 'medium' | 'large' }>(), {
  size: 'medium',
})
```

- 布尔 props 未传时是 `false` 而不是 `undefined`，需要区分「没传」时显式设默认值 `undefined`。
- `withDefaults` 的数组、对象默认值写成工厂函数。
- `defineModel`（3.4+）简化双向绑定。取出的对象不要直接改内部字段，那等于修改父组件的数据。
- 列表 `key` 用稳定 id。用下标时，删除中间一行会让输入框内容、展开状态错位。

## 响应式陷阱

| 写法 | 结果 | 改为 |
|------|------|------|
| `const { name } = userStore`、`const { a } = reactive(...)` | 得到普通值，不再更新 | `storeToRefs(userStore)`、`toRefs(state)` |
| `watch(id, ...)`，`id` 解构自 props（3.5+） | 编译报错 | `watch(() => id, ...)` |
| `useDetail(id)`，`id` 解构自 props（3.5+） | 只传进去初始值，不报错 | `useDetail(() => id)`，内部用 `toValue` |
| `state = reactive(newData)` | 模板仍绑定旧对象 | 用 `ref` 整体替换，或 `Object.assign` |
| `<Child v-model="form">`，`form` 是 `reactive` | 子组件整体替换时丢失响应 | `form` 改用 `ref` |
| `shallowRef` 后 `list.value.push(x)` | 界面不更新 | `list.value = [...list.value, x]` |
| `watch(list, ...)` 后 `list.value.push(x)` | 不触发，默认只看引用 | `{ deep: true }`，或监听具体字段 |
| `watch(() => ({ a: a.value }), ...)` | 任一依赖触发都回调，值没变也算 | 监听数组 `[a, b]` 或单个 getter |

- `deep: true` 监听大对象开销高，且新旧值是同一引用，无法对比。优先监听具体字段；3.5+ 可用 `deep: 1` 限制层数。
- `watch` 回调默认在 DOM 更新之前执行。要读更新后的 DOM，用 `flush: 'post'` 或 `await nextTick()`。
- `watch` 默认不立即执行。依赖路由参数取数时加 `immediate: true`，不要另写一份 `onMounted`。
- 图标等组件对象、图表和编辑器实例放进响应式数据前用 `markRaw` 或 `shallowRef`，否则 Vue 会警告，实例的内部状态也可能被代理破坏。
- 在 `watch` 里修改自己监听的数据，要有明确的终止条件。

## 异步与清理

```ts
import { onScopeDispose, toValue, watch, type MaybeRefOrGetter } from 'vue'

/** 按固定间隔执行，上一次完成后才排下一次；active 为 false 或组件卸载时停止 */
export function usePolling(task: () => Promise<void>, active: MaybeRefOrGetter<boolean>, ms = 3000) {
  let timer: ReturnType<typeof setTimeout> | undefined
  // 每次启停都换一个编号，停止后才返回的旧任务不会再排下一次
  let round = 0

  function schedule(current: number) {
    timer = setTimeout(async () => {
      // 单次失败当作网络抖动，继续下一轮
      await task().catch(() => {})
      if (current === round) schedule(current)
    }, ms)
  }

  function stop() {
    round += 1
    clearTimeout(timer)
  }

  watch(
    () => toValue(active),
    (enabled) => {
      stop()
      if (enabled) schedule(round)
    },
    { immediate: true },
  )
  onScopeDispose(stop)
}
```

- 不用 `setInterval` 套异步请求：接口慢于间隔时请求会叠加。
- 请求返回时组件可能已卸载，Vue 不会报错，但后续的消息提示、`router.push` 仍会执行，把用户从别的页面拉走。
- 模块顶层的 `ref`、定时器、监听是全局共享的，不随组件销毁。

## Pinia

- setup 写法的 store 没有 `$reset`：开发环境调用会抛错，生产环境静默无效。需要重置就自己导出 `reset`。
- `storeToRefs` 只处理状态与 getter，action 直接从 store 解构。
- 登出时重置**所有**与用户有关的 store、动态路由、页签和请求缓存，否则换账号会看到上一个人的菜单和数据。最省事的做法是登出后整页跳转登录页，内存状态随之清空，再单独清理持久化存储。
- 在路由守卫、请求拦截器里，把 `useXxxStore()` 写在函数体内调用。写在模块顶层时 Pinia 可能还没安装。
- 持久化插件写入 localStorage 的字段逐个列出，不整体持久化。多个标签页的内存状态互不同步，刷新令牌前以存储里的值为准。
- 只在一个页面用的状态留在页面里，不放进 store。

## 路由

- 同一路由只变参数（`/order/1` 到 `/order/2`）时组件复用，`onMounted` 不再执行。监听参数重新取数，或给 `RouterView` 设 `key`。
- `route.query.x` 的类型是 `string | null | (string | null)[] | undefined`，取用前先归一化。
- 动态路由在守卫里 `addRoute` 后要重新导航，写 `return { path: to.path, query: to.query, hash: to.hash, replace: true }`。写成 `{ ...to }` 会带上兜底路由的 `name`，刷新后仍是 404。
- 守卫用返回值控制跳转。`next()` 从 Vue Router 5 起在类型上标为废弃，旧写法里漏调或重复调用也容易出错。
- `router.push` 被守卫拦下时不抛错，而是返回一个 failure，不要默认跳转一定成功。

## KeepAlive

- 首次进入时 `onMounted`、`onActivated` 依次触发。数据只在一处加载；返回时要刷新，用标记跳过首次。
- 停用的页面 watch 照常运行。监听 `route.query`、`route.params` 的缓存页会被其他页面的路由变化触发，拿到 `undefined` 去请求。回调里先判断当前路由是不是自己，或用 `onActivated`、`onDeactivated` 控制开关。轮询也要在停用时暂停。
- `include` 按组件名匹配。`<script setup>` 的组件名取自文件名，`views/order/index.vue` 的名字是 `index`，多个页面会撞名。用 `defineOptions({ name: 'OrderList' })`（3.3+）。
- 停用时 DOM 移出文档，内部滚动容器的 `scrollTop` 归零，需要自己记录并在激活时恢复。
- 编辑页保存后返回缓存的列表页，列表不会自动刷新，要传递刷新信号。

## 渲染性能

先保证正确，再测量，再优化用户能感知的部分。用 Vue DevTools 与 Performance 面板定位，不凭感觉改。

| 问题 | 处理 |
|------|------|
| 模板里调用函数做过滤、格式化大列表 | 改用 `computed` |
| 一次渲染上千行（经验值，视单行复杂度） | 分页或虚拟滚动 |
| 大数组、大对象放在 `ref` 里 | `shallowRef`，整体替换 |
| 长列表里每次只有少数项变化 | `v-memo="[item.id, item.selected]"`（3.2+），依赖要列全，漏了就不更新 |
| 首屏包含所有页面 | 路由懒加载 `() => import(...)` |
| 重型组件（编辑器、图表）不一定用到 | `defineAsyncComponent` 加 `v-if` |
| 图片多 | 原生 `loading="lazy"` 或 `<el-image lazy>` |
| 不变的大块内容 | `v-once` |

`v-if` 与 `v-show`：频繁切换用 `v-show`，很少显示或初始化昂贵的用 `v-if`。
