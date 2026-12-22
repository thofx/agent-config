# React 与 antd 陷阱

适用 React 18+ 与 antd 5 / 6。Vue 项目跳过。

## 受控与非受控误用

现象：控件能点，点完又变回原值。原因是传了值却没有监听，组件认为由外部控制。

| 场景 | 受控（值与监听成套） | 非受控（只给初始值） |
|------|----------------------|----------------------|
| Table 每页条数 | `pageSize` + `onChange` | `defaultPageSize` |
| Tree 展开 | `expandedKeys` + `onExpand` | `defaultExpandedKeys`、`defaultExpandAll` |
| Tabs 当前页 | `activeKey` + `onChange` | `defaultActiveKey` |
| Input 内容 | `value` + `onChange` | `defaultValue` |
| Form 字段 | 由 `Form.Item` 接管 | `initialValues` |

```tsx
// 错误：切换每页条数无效，始终 20 条
<Table pagination={{ pageSize: 20, showSizeChanger: true }} />

// 正确：组件自己管理
<Table pagination={{ defaultPageSize: 20, showSizeChanger: true, pageSizeOptions: [10, 20, 50, 100] }} />

// 正确：完整受控，服务端分页用这种
<Table
  pagination={{
    current: page,
    pageSize,
    total,
    showSizeChanger: true,
    onChange: (nextPage, nextSize) => {
      setPage(nextSize === pageSize ? nextPage : 1)
      setPageSize(nextSize)
    },
  }}
/>
```

`Form.Item` 设了 `name` 后，子控件不要再写 `value`、`defaultValue`。

## Tree 的 defaultExpandAll

`defaultExpandAll` 只在组件挂载那一刻生效，由此有两种相反的故障：

- 数据异步加载，挂载时是空数组，数据回来后**一个都不展开**。
- 刷新时写成 `loading ? <Spin /> : <Tree defaultExpandAll />`，或改了 `key`，Tree 重新挂载，用户收起的节点**全部弹开**。

需要「首次全展开，之后保留用户状态」时用受控写法：

```tsx
import { useCallback, useEffect, useRef, useState, type Key } from 'react'
import { Tree } from 'antd'

export interface Category {
  key: string
  title: string
  children?: Category[]
}

const collectKeys = (nodes: Category[]): Key[] =>
  nodes.flatMap((node) => [node.key, ...collectKeys(node.children ?? [])])

export function CategoryTree({ fetchTree }: { fetchTree: () => Promise<Category[]> }) {
  const [categories, setCategories] = useState<Category[]>([])
  const [expandedKeys, setExpandedKeys] = useState<Key[]>([])
  const expandedOnce = useRef(false)

  const load = useCallback(async () => {
    const data = await fetchTree()
    setCategories(data)
    // 只在第一次拿到数据时全展开，之后刷新保留用户的展开状态
    if (!expandedOnce.current && data.length > 0) {
      setExpandedKeys(collectKeys(data))
      expandedOnce.current = true
    }
  }, [fetchTree])

  useEffect(() => {
    void load()
  }, [load])

  return (
    <>
      <button onClick={() => void load()}>刷新</button>
      <Tree treeData={categories} expandedKeys={expandedKeys} onExpand={setExpandedKeys} />
    </>
  )
}
```

## 双轮询

一个 effect 用 `setTimeout` 递归轮询，另一个依赖 status 的 effect 又起 `setInterval`，每个周期请求两次；清理不当还会残留定时器。只保留一套：

```tsx
import { useEffect, useState } from 'react'

export interface Task {
  status: 'IDLE' | 'RUNNING' | 'SUCCESS' | 'FAILED'
  percent: number
}

export function TaskPanel({ getStatus }: { getStatus: () => Promise<Task> }) {
  const [task, setTask] = useState<Task | null>(null)
  const running = task?.status === 'RUNNING'

  // 进入页面只查一次，任何人进来都能看到正在跑的任务
  useEffect(() => {
    let cancelled = false
    getStatus()
      .then((next) => {
        if (!cancelled) setTask(next)
      })
      .catch(() => {})
    return () => {
      cancelled = true
    }
  }, [getStatus])

  // 轮询只有这一处：上一次返回后才排下一次，慢接口不会叠加请求
  useEffect(() => {
    if (!running) return
    let cancelled = false
    let timer: ReturnType<typeof setTimeout>
    const tick = async () => {
      // 单次查询失败当作网络抖动，继续下一轮
      const next = await getStatus().catch(() => null)
      if (cancelled) return
      if (next) setTask(next)
      if (!next || next.status === 'RUNNING') timer = setTimeout(tick, 3000)
    }
    timer = setTimeout(tick, 3000)
    return () => {
      cancelled = true
      clearTimeout(timer)
    }
  }, [running, getStatus])

  return <span>{task?.status ?? '加载中'}</span>
}
```

依赖写 `running` 这个布尔值，不写整个 `task`，否则每次更新进度都重建定时器。`getStatus` 要是稳定引用（模块级函数或 `useCallback`）。

## 异步任务的界面配合

后端改成触发加轮询后（见 async-task-pattern），前端做到：

- 触发按钮在 RUNNING 时 loading 且 disabled，文案带进度，如「处理中 40%」。
- 页面顶部用 `Alert` 加 `Progress` 显示进度。
- 进入页面先查一次状态，任何人、任何时候进来都能看到。
- 状态变成 SUCCESS 时刷新主列表；FAILED 时显示后端给出的失败原因。

## 跨组件刷新：revision counter

场景：一个页签改了分类，另一个页签的下拉框要刷新。为此引入全局 store 偏重，可由共同父级维护一个计数：

```tsx
import { useEffect, useState } from 'react'

function ProductList({ categoryRevision, loadOptions }: { categoryRevision: number; loadOptions: () => void }) {
  // 首次挂载和每次分类变化都重新拉取下拉选项
  useEffect(() => {
    loadOptions()
  }, [categoryRevision, loadOptions])
  return null
}
export function ProductPage({ loadOptions }: { loadOptions: () => void }) {
  const [categoryRevision, setCategoryRevision] = useState(0)
  return (
    <>
      <ProductList categoryRevision={categoryRevision} loadOptions={loadOptions} />
      <button onClick={() => setCategoryRevision((n) => n + 1)}>改分类</button>
    </>
  )
}
```

适合「通知对方重新拉取」这种低频信号。项目已用 TanStack Query 时直接让对应的 query key 失效，不要再加计数。

## 闭包与 effect

- **useCallback 引用过期**：依赖写 `[parent?.id]`，回调里却读 `parent.children`，父对象更新而 id 不变时读到旧值。只读 id 就依赖 id，读了其他属性就依赖 `parent`。开启 `react-hooks/exhaustive-deps`，不要随手禁用。
- **effect 里取数**：清理函数中断请求或置 `cancelled`，返回后先判断再 `setState`。
- **开发环境 effect 执行两次**：`StrictMode` 会挂载、卸载、再挂载，用来暴露缺失的清理。补清理函数，不要删掉 `StrictMode` 或加「只执行一次」的标记。
- **连续更新**：依赖旧值时用 `setCount((n) => n + 1)`。
- **派生数据不进 state**：能从 props 或 state 算出来的在渲染时计算，不用 effect 同步。
- **切换记录时重置内部状态**：给组件设 `key={record.id}`。
- **条件渲染数字**：`{count && <Badge />}` 在 0 时会渲染出「0」，写 `count > 0 &&`。

## antd 其他

- **弹窗里的 Form 残留上一条数据**：`initialValues` 只在初始化和 `resetFields` 时使用，更换它不会更新已有值。`Form.useForm()` 建在弹窗外时，仅销毁弹窗内容也可能残留。打开时 `resetFields()` 后再 `setFieldsValue(record)`；或把弹窗内容抽成子组件，在里面 `useForm` 并设 `key`。
- `destroyOnHidden` 从 antd 5.25 起取代 `destroyOnClose`。
- `onFinish` 只含已挂载的字段。隐藏的 id、版本号不在其中，提交时自己合并。
- 静态方法 `message.xxx`、`Modal.confirm` 拿不到 `ConfigProvider` 的主题和语言，用 `App.useApp()` 或对应的 hook。
- `Table` 必须给稳定的 `rowKey`。用下标作 key，删除或排序后勾选、展开会错位。跨页勾选要设 `rowSelection.preserveSelectedRowKeys`。
- `DatePicker` 的值是 dayjs 对象，提交前转成接口约定的格式。
