# 组件库陷阱

以 Element Plus 2.x 为主，行为在 2.14 源码中核对过；末尾列 Naive UI 的差异。拿不准时直接看 `node_modules` 里的类型和源码，比凭记忆可靠。

## 开关 el-switch

绑定值既不等于 `active-value` 也不等于 `inactive-value` 时，组件**一挂载就触发 `change`**，并把值改成关闭。后端用 0 / 1，前端没配这两个属性时，打开列表就会发出一批「停用」请求。值为 `undefined` 也一样。

```vue
<el-switch
  :model-value="row.enabled"
  :active-value="1"
  :inactive-value="0"
  :loading="row.id === togglingId"
  @change="(value) => toggle(row, Number(value))"
/>
```

用 `:model-value` 加 `@change`，请求成功后再改 `row.enabled`，失败时开关自然停在原位。用 `v-model` 则要自己回滚。需要先确认再切换时用 `before-change`。

## 选择器与清空值

清空后各控件给出的值不同，直接进请求体结果也不同：

| 控件 | 清空后的值 | `JSON.stringify` 后 |
|------|-----------|---------------------|
| `el-input` | `''` | 保留空串 |
| `el-select` 单选、`el-cascader` | `undefined` | **字段消失** |
| `el-input-number`、`el-date-picker` | `null` | `null` |

需要后端收到「清空」时，在组装请求体处统一转换，或给选择器设 `:value-on-clear="null"`（2.7+）。`el-input-number` 要求类型包含 `null`。

- 选项的值与绑定值类型不同（`'1'` 与 `1`）时匹配不上，框里直接显示原始值。
- 远程搜索的下拉，编辑回填时选项里没有当前值，也会显示 id。先把已选项放进 `options`。
- 远程搜索同样有请求竞态。
- 选项超过几百个（经验值）时用 `el-select-v2` 或远程搜索。

## 表格 el-table

- **`row-key`**：树形数据、跨页勾选、受控展开都依赖它。树形表不设 `row-key` 时子行根本不显示。键要全表唯一，父子来自不同表、id 可能重复时加前缀。
- **勾选丢失**：`data` 换成新数组就清空勾选，刷新当前页也会。跨页保留要同时设 `row-key` 和 `<el-table-column type="selection" reserve-selection />`。
- **跨页勾选的残留**：保留下来的是勾选那一刻的旧行对象，行被删除或状态变了也仍在其中。批量操作只取 id，操作成功后调用 `clearSelection()`；切换筛选条件时要么清空，要么让用户看到「已选 N 项」。
- **大数据量**：没有虚拟滚动。几百行乘十几列已可能卡顿（经验值），先分页，确实不能分页再用 `el-table-v2`。
- **服务端排序**：列设 `sortable="custom"` 并监听 `sort-change`。只写 `sortable` 是对当前页排序。
- 高度撑满容器时，父级 flex 子项要有 `min-height: 0`，否则表格把容器撑高，内部不滚动。
- 单元格里不要每行都挂重型组件。每行一个 `el-popover` 或 `el-dropdown` 时，考虑全表共用一个。

## 分页 el-pagination

- 同时监听 `size-change` 和 `current-change`：在第 5 页把每页条数改大，页码超出范围会自动修正，两个事件各发一次请求。只保留一个取数入口，写法见 `api-and-forms.md` 的列表页；或只监听合并后的 `change`（2.4.4+）。
- `change` 在代码改动页码时也会触发，不只是用户点击。在 `change` 里请求、又在查询按钮里手动请求，就会重复。

## 表单 el-form

- **`resetFields` 恢复的是表单项挂载时的值**，不是空值。先给表单赋了第一条记录、弹窗才首次渲染，之后「新增」时重置出来的就是第一条的数据。做法：弹窗用 `destroy-on-close`，并由代码显式赋初值，不依赖 `resetFields` 清空。
- `el-form-item` 没写 `prop`，或 `prop` 与 `model` 路径不一致，校验和重置都静默失效。动态列表写 `:prop="`items.${index}.name`"`。
- `validate()` 不传回调时，校验失败是 Promise 拒绝，要 `.catch(() => false)` 或 `try/catch`。
- 动态切换 `rules` 会立即校验并显示红字，不需要时设 `:validate-on-rule-change="false"`。
- 数字字段配 `min`、`max` 规则时要写 `type: 'number'`，否则按字符串校验，填对了也报错。
- 表单里只有一个输入框时，回车会触发浏览器原生提交并刷新页面，加 `@submit.prevent`。
- 后端返回字段级错误时，用 `el-form-item` 的 `error` 属性显示在对应字段下。

## 弹窗与消息

- 内容首次打开才渲染，打开前 `ref` 取不到；关闭后默认不销毁，状态会留到下次。
- 取数、保存期间的关闭行为见 `api-and-forms.md` 的编辑弹窗。
- `ElMessageBox.confirm` 点取消会拒绝 Promise，不处理就是控制台里的未捕获错误。不要让取消走进「操作失败」的提示。
- `ElMessageBox` 的 `dangerouslyUseHTMLString` 有 XSS 风险，需要富内容时传 VNode。
- 按需引入时，手动 `import { ElMessage }` 可能没有样式，表现为提示出现在页面底部且无样式。单独引入对应的 `style/css`。
- 按钮 `disabled` 后不触发鼠标事件，外层 `el-tooltip` 不显示禁用原因，在中间包一层 `span`。
- 混用两套带弹层的库（如 vxe-table）时注意 `z-index`，弹窗内的提示可能被遮罩压住，在入口统一设置起始值。

## 日期控件

- 不设 `value-format` 时值是 `Date`，序列化成 UTC：东八区选 1 月 1 日，请求体里是前一天 16:00。设 `value-format="YYYY-MM-DD"`，或 `value-format="x"` 得到毫秒数。
- 选日期范围做时间过滤，结束日是当天 00:00，会漏掉最后一天。与后端约定用「小于次日零点」，或设 `default-time`。

## 按需引入的类型

`components.d.ts` 由插件在编译时生成。它没提交、内容不全时，模板里组件的属性不受检查，也可能报隐式 `any`。在 `env.d.ts` 引用 `element-plus/global`，组件类型就不依赖这份文件。

## Naive UI 差异

| 主题 | Element Plus | Naive UI |
|------|--------------|----------|
| 表单项字段 | `prop` | `path` |
| 表单重置 | `resetFields()` | 只有 `restoreValidation()`，只清错误，值要自己重置 |
| 开关取值 | `active-value` / `inactive-value` | `checked-value` / `unchecked-value` |
| 选择器清空 | `undefined` | `null` |
| 选项 | `<el-option>` 子组件 | `options` 数组 |
| 表格列 | `<el-table-column>` 子组件 | `columns` 数组，单元格用 `render` 返回 VNode |
| 表格行键 | `row-key="id"` | `:row-key="(row) => row.id"`，勾选必须设 |
| 服务端分页 | 独立的分页组件 | 表格的 `pagination` 加 `remote`，漏写 `remote` 会在前端再切一次页 |
| 大表格 | `el-table-v2` | `virtual-scroll` 加 `max-height` |
| 日期值 | 默认 `Date` | 默认毫秒时间戳，要字符串用 `v-model:formatted-value` 加 `value-format` |
| 消息 | `ElMessage` 可在任意处调用 | `useMessage()` 需要外层 `n-message-provider` 且在 setup 内调用；拦截器里用 `createDiscreteApi` |

两者都不校验取值类型，`'1'` 与 `1` 不匹配的问题相同。
