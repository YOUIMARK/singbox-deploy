package trafficcontrol

import (
	"sync"
	"sync/atomic"
	"testing"

	"github.com/gofrs/uuid/v5"
)

// 连接总量在整个并发关闭阶段恒定。清理关闭历史、重复 Close 均不应影响用户累计。
func TestUserTotalsDuringClose(t *testing.T) {
	m := NewManager()
	var n uint64
	epoch, _, rows, err := m.UserTotals(false, false, &n)
	if err != nil || rows == nil || len(rows) != 0 {
		t.Fatal("首次空快照无效")
	}
	if _, _, next, _ := m.UserTotals(true, false, &n); next != nil {
		t.Fatal("空闲时不应复制快照")
	}
	const count = 4096
	var list []*connTracker
	for i := 0; i < count; i++ {
		c := &connTracker{manager: m}
		c.metadata.ID = uuid.Must(uuid.NewV4())
		c.metadata.Metadata.Inbound = "in"
		c.metadata.Metadata.User = []string{"a", "b"}[i%2]
		c.metadata.Upload = new(atomic.Int64)
		c.metadata.Download = new(atomic.Int64)
		c.metadata.Upload.Store(int64(1 + i%2))
		c.metadata.Download.Store(7)
		m.join(c)
		list = append(list, c)
	}
	check := func(idle, omit bool) {
		id, _, snapshot, err := m.UserTotals(idle, omit, &n)
		if id != epoch || err != nil || len(snapshot) != 2 {
			t.Fatal("实例或用户丢失")
		}
		for i, name := range []string{"a", "b"} {
			row := snapshot[UserKey{"in", name}]
			if omit && len(row.Active) != 0 || idle && !omit && len(row.Active) != count/2 {
				t.Fatal("活跃 ID 与请求模式不一致")
			}
			if row.Upload != int64(1+i)*count/2 || row.Download != 7*count/2 {
				t.Fatal(name, row.Upload, row.Download)
			}
		}
	}
	check(true, false)
	check(true, true)
	var wg sync.WaitGroup
	for i := 0; i < 8; i++ {
		wg.Go(func() {
			for j := i; j < count; j += 8 {
				m.leave(list[j])
				m.leave(list[j])
				if j%53 == 0 {
					m.Clear()
				}
			}
		})
	}
	for i := range 50 {
		check(false, i%2 == 0)
	}
	wg.Wait()
	m.Clear()
	check(false, true)
	if n != count || len(m.ClosedConnections()) != 0 {
		t.Fatal("关闭去重或历史清理异常")
	}
	if _, _, next, _ := m.UserTotals(true, true, &n); next != nil {
		t.Fatal("全部关闭后空闲检测异常")
	}
}
