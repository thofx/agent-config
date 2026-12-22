# 界面重构丢失内容的例子

SKILL.md 第 7 节的展开。前两个例子用 React，Vue 的 `el-dialog` 插槽、`el-table-column` 作用域插槽会出同样的问题。

## 弹窗的标题和底部被简化

```tsx
// 重构前：标题区有按条件显示的按钮
<Modal
  title={
    <div className="flex justify-between">
      <span>订单详情</span>
      {editing ? (
        <Space>
          <Button onClick={cancel}>取消</Button>
          <Button type="primary" onClick={save}>保存</Button>
        </Space>
      ) : (
        <Button onClick={startEdit}>编辑</Button>
      )}
    </div>
  }
  footer={[
    <Button key="download" type="primary" onClick={download}>下载原件</Button>,
    <Button key="close" onClick={close}>关闭</Button>,
  ]}
/>

// 重构后：标题成了纯文本，编辑、保存、取消没有了；下载丢失；Button 退化为原生 button
<Modal
  title={`订单详情 - ${order.no}`}
  footer={[<button key="edit">编辑</button>, <button key="close">关闭</button>]}
/>
```

核对：标题、底部的结构；每个 `条件 && <Button>`；按钮总数；组件库组件；每个按钮的点击事件、loading 和禁用条件。

## 复杂渲染被换成一个字段

```tsx
// 重构前：解析变更前后的 JSON，逐字段对比，新增、删除、修改用不同颜色
{ title: '变更详情', key: 'detail', render: (_, row) => <ChangeDiff before={row.beforeValue} after={row.afterValue} /> }

// 重构后：接口确实有这个字段，但库里一直是空的，整列显示「-」
{ title: '变更摘要', dataIndex: 'changeSummary', render: (value) => value || '-' }
```

核对：数据来源有没有变；新字段在库里是否真有数据；颜色、对比、条件显示是否还在。

## 提取 hook / composable 时清空了调用方的值

```ts
// 错误：调用方先设值，再打开，内部又清空，弹窗里是空的
const open = () => {
  text.value = ''
  visible.value = true
}

// 正确：初始值由参数传入，清空放在关闭时
const open = (initialText = '') => {
  text.value = initialText
  visible.value = true
}
const close = () => {
  visible.value = false
  text.value = ''
}
```

提取 `open` / `show` 前，搜索所有调用处，看打开之前有没有先设置状态。关闭动画期间清空会让用户看到内容闪一下时，改到动画结束的事件（`el-dialog` 的 `closed`）里清空。

## Vue 子组件样式失效

父组件 `scoped` 样式里的 `.item` 只作用于父组件模板和子组件的根元素。内容搬进子组件后，把对应样式一起搬过去；确实需要从外面改内部样式时用 `:deep(.item)`。
