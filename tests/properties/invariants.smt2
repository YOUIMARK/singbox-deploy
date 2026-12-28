; 批量添加的归纳步。Int 仅代表 tag 身份，允许存在未托管的手工配置。
(set-logic QF_AUFLIA)
(declare-const configured (Array Int Bool))
(declare-const managed (Array Int Bool))
(declare-const occupied (Array Int Bool))
(declare-const key Int)
(declare-const q Int)
(define-fun indexed ((t Int)) Bool
  (= (select occupied t) (or (select configured t) (select managed t))))
(define-fun accepted () Bool (not (select occupied key)))
(define-fun step ((a (Array Int Bool))) Bool
  (select (ite accepted (store a key true) a) q))
(assert (and (indexed key) (indexed q)))
(assert (=> (select managed q) (select configured q)))
; 检查与逐项查重等价、更新后索引正确、登记有配置、无关项不变且同一键无法再次通过。
(assert (not (and
  (= accepted (and (not (select configured key)) (not (select managed key))))
  (= (step occupied) (or (step configured) (step managed)))
  (=> (step managed) (step configured))
  (=> (distinct q key) (and (= (step configured) (select configured q))
                           (= (step managed) (select managed q))))
  (=> (= q key) (step occupied)))))
(check-sat)

(reset)
(set-logic QF_LIA)
; 同一连接、单方向、同一账期，游标未淘汰。初始累计等于历史最大绝对读数。
(declare-const old Int)
(declare-const total Int)
(declare-const sample Int)
(assert (and (>= old 0) (= total old) (>= sample 0)))
(define-fun charge ((last Int) (current Int)) Int
  (ite (> current last) (- current last) 0))
(define-fun cursor () Int (ite (> sample old) sample old))
(define-fun updated () Int (+ total (charge old sample)))
(assert (not (and (= updated cursor) (>= updated total) (= (charge cursor sample) 0))))
(check-sat)

(reset)
(set-logic QF_LIA)
; 首帧含至多 W 个关闭 ID，顺序任意。其后 k 个不同的新关闭 ID 按事件顺序追加。
; 旧 ID 若仍可能在最新窗口中，必有 k < W。新 ID 若仍在窗内，其后最多 W-1 项。
(declare-const w Int)
(declare-const k Int)
(declare-const after Int)
(declare-const previous Bool)
(assert (and (> w 0) (>= k 0) (>= after 0)))
(assert (ite previous (and (< k w) (<= after (+ (- w 1) k)))
                      (and (< after k) (< after w))))
; 尝试找到仍可能被回放，却在下一首帧前已被淘汰的 ID。
(assert (>= after (- (* 2 w) 1)))
(check-sat)

(reset)
(set-logic QF_UF)
; 卸载 helper 的 ready 事实只能在停止、禁用、服务文件撤下和 reload 成功后建立。
(declare-const stopped Bool)
(declare-const disabled Bool)
(declare-const service_removed Bool)
(declare-const reloaded Bool)
(declare-const ready Bool)
(define-fun next_ready () Bool
  (and stopped disabled service_removed reloaded))
(assert (= ready next_ready))
(assert (not (=> ready
  (and stopped disabled service_removed reloaded))))
(check-sat)
