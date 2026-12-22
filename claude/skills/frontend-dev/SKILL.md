---
name: frontend-dev
description: 前端开发规范与踩坑清单，覆盖 Vue 3、React、TypeScript、Element Plus、antd、Pinia、Vite、uni-app。编写、修改或排查页面、组件、表单、表格、接口调用、样式时触发。
paths:
  - "**/*.vue"
  - "**/*.tsx"
  - "**/*.jsx"
  - "**/*.ts"
  - "**/*.js"
  - "**/*.css"
  - "**/*.scss"
  - "**/*.less"
  - "**/*.html"
  - "**/package.json"
  - "**/vite.config.*"
---

# 前端开发

项目自身规范优先于本技能。动手前先看 `package.json` 的实际版本、一个同类页面的写法，以及项目是否已有请求封装、表格、弹窗等公共组件；有就用，不另起一套。

新项目没有约定时的默认选择：

| 层级 | Vue（首选） | React（备选） |
|------|------------|--------------|
| 框架 | Vue 3 + TypeScript，`<script setup>` | React 18+ + TypeScript |
| 构建 | Vite | Vite |
| 路由 | Vue Router 4 / 5 | React Router |
| 状态 | Pinia | Zustand，服务端数据用 TanStack Query |
| UI 库 | Element Plus（或 Naive UI，不混用） | Ant Design |

## 何时读 references

| 文件 | 什么时候读 |
|------|-----------|
| `references/api-and-forms.md` | 写请求封装、列表页、编辑弹窗、提交逻辑；含可直接套用的完整示例 |
| `references/vue.md` | 写 composable、watch、store、路由守卫、KeepAlive 页面，或做渲染性能优化 |
| `references/component-libs.md` | 用 Element Plus 的表格、表单、分页、开关、选择器、日期控件；或项目用 Naive UI |
| `references/react-antd.md` | 项目是 React 或 antd |
| `references/ui-style.md` | 新建页面、调整视觉、写界面文案、组织样式文件 |
| `references/build-and-tooling.md` | 改 Vite 配置、环境变量、分包；样式或热更新异常；类型检查结果可疑 |
| `references/miniapp-pitfalls.md` | uni-app 或小程序 |
| `references/date-time.md` | 日期加减、账期、日期控件取值与展示 |

## 界面风格

默认做成成熟的企业后台，不做宣传页：组件库默认主题，黑白灰为主加一个主色，动效只留 hover、focus、loading 这类必要反馈。

禁止以下常见的 AI 风格，除非产品明确要求：

- 蓝紫霓虹渐变、大面积渐变、发光描边、玻璃拟态、赛博或暗黑科技风。
- 装饰性几何图形、无意义的动效堆叠、多套图标混用。
- 界面文案里用 emoji。
- 编造的统计数字、趋势百分比、占位功能入口。没有数据来源就不展示。

不清楚是后台还是对外宣传页、有没有品牌色或参考站点时，先问再做。

## 请求与页面状态

1. **请求竞态**：快速切换筛选、分页、页签时，先发的请求可能后返回，把新结果盖掉。每次取数前中断上一次，返回后确认仍是最新的才写入；`finally` 里关 loading 也要判断，否则旧请求会提前关掉新请求的加载态。防抖只减少请求次数，不解决竞态。
2. **状态要处理全**：loading、empty、error（带重试）、无权限、disabled、submitting。请求失败显示成「暂无数据」会让用户误以为数据没了。空态区分「没有数据」和「没有符合条件的数据」。
3. **回填失败不能保存**：编辑页详情没取到时，表单是空的或是上一条的值，保存就会清空后端数据。未加载完或加载失败时禁用保存，不要用 `.catch(() => [])` 把失败当成空集合。
4. **重复提交**：进入提交函数第一行就上锁，再做异步校验；按钮同时置 loading。前端锁只改善体验，真正的幂等由后端保证。
5. **非成功响应不能静默**：业务码非成功和网络异常都要提示用户，并让 Promise 走失败分支。提示只在一处做，拦截器已提示的页面不再弹第二次；主动取消的请求不提示。
6. **不靠加大超时或自动重试掩盖慢接口**：接口跑到几十秒、用户反复点击，根因多在后端是同步接口，改成触发加轮询，见 async-task-pattern。大文件下载例外，要单独放开全局超时。

## 请求体完整性

界面上能选能填的每个字段，都必须进入请求体。典型事故是页面有支付方式选择器，提交时漏传 `payMethod`，选择形同虚设；或编辑页漏传字段，整体覆盖式的更新接口把它清空。

- 给请求体单独定义类型，字段写成必填，可空的写 `string | null`，不写 `remark?: string`。可选字段漏传时编译器不会报错。
- 先弄清更新接口的语义：整体覆盖的，要把界面不展示的字段（版本号、来源等）从详情里原样带回；部分更新的，只传改动的字段。
- `JSON.stringify` 会丢掉值为 `undefined` 的字段。用户清空一个值时传 `undefined`，后端收不到，看起来就是「清空后保存不生效」。按接口约定传 `null` 或空串。
- 筛选条件相反：空串不要传，`categoryIds: ['']` 会被后端当成有效条件，查出 0 条。
- 前端校验镜像后端约束（长度、范围、必填），少一次网络往返；后端校验仍不可省。

## 类型

- 请求函数用泛型返回业务类型：`get<User>(url)`。函数返回 `unknown` 时去改这个函数，不要在每个调用处写 `as`，更不要 `as any`。
- 泛型和 `as` 都只是声明，不校验数据。首次对接要拿真实响应核对字段名、类型、是否可空。需要 `as unknown as` 才能过编译，几乎总说明类型定义已经与接口不一致，应改定义。
- **id 默认用 `string`**：雪花 id 超过 2^53，`JSON.parse` 成 number 时精度已经丢失，之后再转 string 无用。后端应以字符串下发，前端全程不做 `Number(id)`。UUID 类 id 转数字得到 `NaN`，字段会静默丢失。
- 枚举映射用 `Record<OrderStatus, Meta>` 或 `satisfies Record<OrderStatus, Meta>`，新增状态漏写就编译失败。运行时仍要给未知值兜底，后端可能先上线新状态。
- 展示空值用 `value ?? '—'`，不用 `||`，否则 0 也变成「—」。
- 公共类型（分页结果、统一响应）只定义一份，各处 `import type`，不在每个 api 文件里重复写。

## Vue 要点

- **解构 props**：Vue 3.5 起 `const { id } = defineProps()` 保持响应式，但传给 `watch` 或 composable 时要写成 `() => id`；3.4 及以下解构即丢失响应，用 `props.id` 或 `toRefs`。`reactive` 对象和 store 直接解构在任何版本都丢失响应，store 用 `storeToRefs`。
- **computed 里不改数据**：`list.value.sort()` 会改动源数组，写成 `[...list.value].sort()`。请求、赋值放进 `watch` 或事件函数。
- **ref 取出的是代理**：`editing.value === rawRow` 恒为 `false`，判断同一行要比 id。
- **await 之后注册无效**：composable 里 `await` 之后再调 `onMounted` 不会执行，再建的 `watch` 不随组件卸载停止。先同步注册，再发请求。
- **卸载要清理**：定时器、事件监听、`ResizeObserver`、图表实例、在途请求、`URL.createObjectURL` 生成的地址。
- **大对象用 `shallowRef`**：大列表、图表和编辑器实例。更新时整体替换 `.value`，改内部字段不触发更新。
- **KeepAlive 页面**：首次进入时 `onMounted` 与 `onActivated` 都会触发，数据加载只放一处；页面被缓存后 watch 仍在运行，监听路由参数的页面会被别的页面触发。

## React 要点

- **受控与非受控**：传 `pageSize`、`expandedKeys`、`activeKey`、`value` 就必须同时传监听；只想给初始值用 `defaultXxx`。只传值不监听，控件看似可点，实际无效。
- **轮询只能有一套**：mount 时只查一次状态，轮询由依赖 `running` 的 effect 接管。两套并存会成倍请求、残留定时器。
- **依赖数组写全**：回调里读了 `parent.children`，依赖就要写 `parent`，只写 `parent?.id` 会读到旧对象。

## 改动时容易漏的同步点

- 表格新增列：列定义、列显隐开关、显隐标签、导出列要一起改。能从同一份列定义派生的就派生，不手写三份。
- 新增 Tab 或页面：组件文件存在不等于已注册，检查 Tab 配置、路由、菜单与权限。
- 新增文案：所有语言包一起补。
- 改分类等基础数据后，其他页签、下拉框、缓存页面里的旧数据要能刷新。

## 安全

- `v-html`、`dangerouslySetInnerHTML`、消息框的 HTML 模式、图表 tooltip 的 HTML 字符串都不转义。内容含用户输入或后端富文本时，先用 DOMPurify 清洗；能用文本或 VNode 就不用 HTML。
- `:href` 绑定的外部地址只放行 `http(s)`，挡住 `javascript:`。登录回跳地址只允许站内路径，注意 `//evil.example` 也以 `/` 开头。
- 密钥、口令不进前端代码。`VITE_` 前缀的变量会原样打进产物。
- 前端隐藏按钮不是权限控制，后端必须校验。

## 排查信号

| 现象 | 先怀疑 |
|------|--------|
| 连续热更新后布局错乱、scoped 样式失效 | HMR 累积态。先硬刷新，恢复就不用改代码；仍异常再查代码 |
| type-check 通过，页面上某个导入却是 `undefined` | Vite 旧缓存。重启 dev server，仍不行再删 `node_modules/.vite` |
| 筛选切换快时结果对不上条件 | 请求竞态 |
| 打开列表就发出一批更新请求 | `el-switch` 的值与 `active-value` 类型不匹配 |
| 下拉框显示一串 id | 选项未加载，或值类型不一致（`'1'` 与 `1`） |
| 每页条数点了没反应 | 受控属性没有监听 |
| 刷新页面后 404，点菜单进入正常 | 动态路由未注册就匹配了兜底路由，或服务器没配 history 回退 |
| 发版后点菜单白屏 | 旧页面请求已删除的分包文件 |

涉及浏览器剪贴板、CDN、第三方平台的怪现象，先抓真实数据，见 external-system-debugging。

## 完成前自检

1. 跑项目自己的类型检查、lint 和相关单测。根 `tsconfig.json` 是 `files: []` 加 `references` 时，`vue-tsc --noEmit` 什么都不检查却返回成功，要用 `vue-tsc --build`。
2. 实际打开页面走一遍：首次加载、空数据、接口失败、快速切换筛选、连点提交、关闭弹窗后打开另一条、刷新页面。无法打开时明确说明没有验证，不要只凭类型检查宣称完成。
3. 看控制台有没有新增警告，看 Network 有没有重复请求，核对提交的请求体字段是否齐全。
4. 竞态与防重复提交适合写单测：用手动兑现的 Promise 控制返回顺序，断言旧结果不覆盖新结果。
