"""生成按用户累计的快照，验证丢帧、重放、跨节点、断流及账期边界。"""
import sys
import tempfile
import queue
import threading
import time
from contextlib import closing
from copy import deepcopy
from pathlib import Path
from random import Random
from unittest.mock import Mock, patch

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "support"))
from traffic import monitor
from traffic_meter import Meter, OMIT_ACTIVE, USER_TOTALS, fields, subscribe
from users import account, read, write


def number(n):
    return bytes([n]) if n < 128 else bytes([128 | n & 127]) + number(n >> 7)


def field(n, value):
    if isinstance(value, int):
        return number(n << 3) + number(value)
    return number(n << 3 | 2) + number(len(value)) + value


def row(tag, name, up, down, ident=None):
    data = field(1, tag) + field(2, name) + field(3, up) + field(4, down)
    return field(3, data + (field(5, ident) if ident else b""))


def snapshot(*rows, epoch=1, first=True, started=None):
    meta = field(1, bytes([epoch])*16) + field(2, started or m.start_ms + 1)
    return field(2, int(first)) + field(1001, meta + b"".join(rows))


def reload_meter():
    meter = Meter(directory)
    meter.configure(reg)
    return meter


def invalid(data, first=True):
    before = deepcopy(m.state)
    try:
        m.receive(data, first)
    except ValueError:
        assert before == m.state
    else:
        raise AssertionError("不应接纳异常快照")


assert dict(fields(USER_TOTALS)) == {1001: 1}
assert dict(fields(USER_TOTALS + OMIT_ACTIVE)) == {1001: 1, 1002: 1}
with tempfile.TemporaryDirectory() as tmp:
    directory = Path(tmp)
    write(directory / 'ledger.json', dict(version=1, totals={}, live={}, closed=[], reset={}))
    guest = 'guest-1234567890abcdef'
    users = {'owner': account('本人', 0), guest: account('访客', 0)}
    for user in users.values():
        user['nodes'] = {'a': True, 'b': True}
    reg = dict(nodes=[dict(id=k, inbound_tag=k, profile='vless_ws') for k in ('a', 'b')],
               sharing=dict(day=1, zone='UTC', users=users, api={}))
    m = reload_meter()
    assert m.omit_active
    users[guest]['enabled'] = False
    m.configure(reg)
    assert not m.omit_active
    users[guest]['enabled'] = True
    users[guest]['limit'] = 1
    m.configure(reg)
    m.check_quota(guest)
    assert m.fast() and not m.omit_active
    users[guest]['limit'] = 0
    m.configure(reg)
    assert m.omit_active and not m.fast()
    rng = Random(18029)
    reads = [[0, 0] for _ in range(4)]
    for i in range(1200):
        for pair in reads:
            pair[0] += rng.randrange(10**8)
            pair[1] += rng.randrange(10**8)
        if i % 7 and rng.randrange(3):
            continue
        rows = [row(b'a', b'a', *reads[0]), row(b'b', b'b', *reads[1]),
                row(b'a', guest.encode(), *reads[2]), row(b'b', guest.encode(), *reads[3]),
                row(b'other', guest.encode(), 10**12, 99)]
        rng.shuffle(rows)
        first = i % 7 == 0
        m.receive(snapshot(*rows, first=first), first)
        for _ in range(rng.randrange(4)):
            rng.shuffle(rows)
            m.receive(snapshot(*rows), True)
        assert m.totals == {'owner': list(map(sum, zip(*reads[:2]))), guest: list(map(sum, zip(*reads[2:])))}
        if first:
            assert m.save()
            m = reload_meter()
    invalid(snapshot())
    invalid(snapshot(epoch=2, first=False), False)
    invalid(snapshot(row(b'a', b'a', 1, 2)))
    invalid(snapshot(*rows, rows[0]))
    invalid(snapshot(*rows) + snapshot(epoch=2))
    invalid(snapshot(*rows, field(1, bytes([2])*16)))
    invalid(snapshot(*rows, field(2, 1)))
    invalid(snapshot(field(3, field(1, b'a') + field(2, b'a') + field(3, 12) + field(3, 13)), epoch=2))
    invalid(snapshot(*rows)[:-1])
    invalid(snapshot(row(b'a', b'a', 2**63, 4), epoch=2))
    invalid(snapshot(epoch=0))
    invalid(field(2, 1) + field(1, b'bad'))
    invalid(field(2, 0), False)
    # 实例更换从零补差，清零只改变本期用量，已收费的累计量不能再进入账本。
    before = m.totals['owner'][:]
    m.receive(snapshot(row(b'a', b'a', 40, 10), epoch=2), True)
    assert m.totals['owner'] == [before[0] + 40, before[1] + 10]
    users['owner'].update(reset='next', limit=5)
    m.configure(reg)
    assert not m.omit_active
    assert m.save()
    m = reload_meter()
    ident = b'11111111-1111-1111-1111-111111111111'
    with patch('traffic_meter.disconnect') as close:
        m.receive(snapshot(row(b'a', b'a', 43, 12, ident), epoch=2, first=False), False)
        close.assert_called_once_with({}, ident.decode())
    assert m.totals['owner'] == [3, 2] and m.save()
    # 读数不变时，仍需用新 ID 断流。旧补丁核心也可能在精简请求中返回 ID。
    other = b'22222222-2222-2222-2222-222222222222'
    with patch('traffic_meter.disconnect') as close:
        m.receive(snapshot(row(b'a', b'a', 43, 12, other), epoch=2, first=False), False)
        close.assert_called_once_with({}, other.decode())
    invalid(snapshot(row(b'a', b'a', 44, 12, ident), row(b'b', b'b', 0, 0, ident), epoch=2))
    invalid(snapshot(row(b'a', b'a', 44, 12, b'bad'), epoch=2))
    assert m.totals['owner'] == [3, 2]
    saved = read(m.path)
    assert saved['version'] == 2 and not saved['live'] and not saved['closed']
    # 残缺或混用的游标不能触发再次全量收费，也不能以清零掩盖错误。
    cursor = saved['counters']
    for change in [dict(version=1), dict(live={'x': ['owner', 1, 2]}), dict(closed=['x']),
                   dict(counters={}), dict(reset={}), dict(reset={'owner': None, guest: ''}),
                   dict(schedule=[0, 'UTC']), dict(cycle=False), dict(counters=dict(cursor, epoch='0'*32)),
                   dict(counters=dict(cursor, gap='false'))] + [
                       dict(counters=dict(cursor, values={'owner': pair}))
                       for pair in (None, [1], [True, 0], [-1, 0], [2, '3'])]:
        broken = dict(saved, **change)
        write(m.path, broken)
        try:
            reload_meter()
        except ValueError:
            assert read(m.path) == broken
        else:
            raise AssertionError('损坏的累计账本被接受')
    write(m.path, saved)
    # 强杀 / 写盘失败后用同一帧从旧游标恢复。
    m.receive(snapshot(row(b'a', b'a', 50, 20), epoch=2), True)
    with patch('traffic_meter.write', side_effect=OSError('disk full')):
        assert not m.save()
    m = reload_meter()
    m.receive(snapshot(row(b'a', b'a', 50, 20), epoch=2), True)
    assert m.totals['owner'] == [10, 10]
    m.state['cycle'] -= 1
    m.rollover()
    m.save()
    m = reload_meter()
    m.receive(snapshot(row(b'a', b'a', 89, 90), epoch=2, started=m.start_ms-1), True)
    assert m.totals['owner'] == [0, 0]
    m.receive(snapshot(row(b'a', b'a', 90, 91), epoch=2, started=m.start_ms-1), True)
    assert m.totals['owner'] == [1, 1]
    # 在线且空闲跨期，随后才停机。新账期内的增量仍属于本期。
    m.state['cycle'] -= 1
    m.rollover(connected=True)
    assert m.save()
    m = reload_meter()
    for _ in range(2):
        m.receive(snapshot(row(b'a', b'a', 170, 98), epoch=2, started=m.start_ms-1), True)
        assert m.totals['owner'] == [80, 7] and m.save()
        m = reload_meter()
    # 新实例始于新账期时，离线跨期也能确定全部读数属于本期。
    m.state['cycle'] -= 1
    m.rollover()
    m.receive(snapshot(row(b'a', b'a', 1, 1), epoch=3), True)
    assert m.totals['owner'] == [1, 1]
    # 换回官方核心，第一份回放恢复逐连接去重。
    conn = field(2, b'a') + field(10, b'a') + field(16, 3) + field(17, 7)
    data = field(1, field(2, ident)+field(3, conn)) + field(2, 1)
    for _ in range(2):
        m.receive(data, True)
        assert m.save() and m.state['version'] == 1
        m = reload_meter()
        assert m.totals['owner'] == [4, 8]
    # 旧监控已对同一实例收费，第一次切换只立基线，第二次补差。
    # 先清空 API 回放，旧监控也就没有任何活跃或关闭 ID 可供判断。
    m.receive(field(2, 1), True)
    assert not m.live and not m.closed and m.save()
    legacy = read(m.path)
    for amount, token, expected in [([4, 8], '', [5, 9]), ([0, 0], 'next', [1, 1]),
                                    ([0, 0], '', [101, 101])]:
        legacy['totals']['owner'] = amount
        users['owner']['reset'] = legacy['reset']['owner'] = token
        write(m.path, legacy)
        m = reload_meter()
        for count in (100, 101):
            m.receive(snapshot(row(b'a', b'a', count, count), started=m.start_ms), True)
            assert m.save()
            m = reload_meter()
        assert m.totals['owner'] == expected
    # 换核后不受上一实例的非零用量影响。
    legacy['totals']['owner'] = [4, 8]
    write(m.path, legacy)
    m = reload_meter()
    for count in (100, 101):
        m.receive(snapshot(row(b'a', b'a', count, count), started=m.legacy_saved+1), True)
    assert m.totals['owner'] == [105, 109]


# 读线程卡在已满的队列时，切换订阅不能等待五秒 put 超时。
full = threading.Event()


class TestQueue(queue.Queue):
    def put(self, *args, **kwargs):
        if self.full():
            full.set()
        return super().put(*args, **kwargs)


with patch('traffic_meter.queue.Queue', TestQueue), \
        patch('traffic_meter.request', return_value=(Mock(), None)), \
        patch('traffic_meter.frame', return_value=b'frame'):
    with closing(subscribe({}, False, True)) as frames:
        next(frames)
        next(frames)
        assert full.wait(2)
        then = time.monotonic()
    assert time.monotonic() - then < 2


# 精简首帧返回前，原同步请求超时，管理器发起停用。必须重新订阅并断流后才确认。
with tempfile.TemporaryDirectory() as tmp:
    root = Path(tmp)
    directory = root / 'state/users'
    directory.mkdir(parents=True)
    (root / 'run').mkdir()
    sync = root / 'run/users.sync'
    registry = root / 'state/registry.json'
    users['owner'].update(enabled=True, limit=0, reset='')
    write(registry, reg)
    write(directory / 'ledger.json', dict(version=1, totals={}, live={}, closed=[], reset={}))
    sync.touch()
    modes = []

    class Done(Exception):
        pass

    def stream(api, fast, omit):
        modes.append(omit)
        assert sync.exists() and len(modes) <= 2
        if omit:
            sync.rename(sync.with_suffix('.expired'))
            users['owner']['enabled'] = False
            write(registry, reg)
            sync.touch()
            yield snapshot(row(b'a', b'a', 19, 7))
            raise AssertionError('旧订阅误确认新请求')
        yield snapshot(row(b'a', b'a', 19, 7, ident))
        assert not sync.exists()
        raise Done

    def close(api, connection):
        assert connection == ident.decode() and sync.exists()

    with patch('traffic.subscribe', stream), patch('traffic_meter.disconnect', side_effect=close) as cut:
        try:
            monitor(root)
        except Done:
            pass
        assert modes == [True, False] and cut.call_count == 1
    assert read(directory / 'ledger.json')['totals']['owner'] == [19, 7]

print('user-totals ok')
