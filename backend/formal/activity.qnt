// quint verify activity.qnt --backend tlc --invariant safe
// Negative control: quint run activity.qnt --step legacy --invariant safe
// One unit abstracts a minute. Check *all* histories of the finite machine:
// two foreground windows, no window (lock/failure), delays 1..5 and every
// possible last input in the poll interval (-1 means no new input).
// Offset 0 represents a newly delivered event sharing the previous poll tick.
module activity {
  pure val timeout = 3
  var remaining: int
  var owner: int
  var correct: bool
  var down: bool

  action init = all { remaining' = timeout, owner' = 1, correct' = true, down' = false }
  pure def smaller(a, b) = if (a < b) a else b
  pure def positive(n) = if (n > 0) n else 0

  action poll(oldRule: bool): bool = {
    nondet delta = (if (oldRule) Set(4) else 1.to(5)).oneOf()
    nondet eventAt = (if (oldRule) Set(-1) else (-1).to(delta)).oneOf()
    // 0: device mouse, 1: key down, 2: key up, 3: no device (injected).
    nondet kind = 0.to(3).oneOf()
    nondet window = (if (oldRule) Set(2) else 0.to(2)).oneOf()
    nondet powerRequest = (if (oldRule) Set(true) else Set(false, true)).oneOf()
    val available = window != 0
    val inputAt = if (kind == 3 or (kind == 1 and down)) -1 else eventAt
    val renewed = inputAt >= 0
    val limit = if (oldRule and powerRequest) timeout * 20 else timeout
    val expiry = if (renewed) inputAt + limit
                 else if (remaining > 0) remaining + limit - timeout else 0
    val left = if (available) positive(expiry - delta) else 0
    // Half-open intervals attributed to previous and resumed windows.
    val split = renewed and (remaining == 0 or inputAt > remaining)
    val prevEnd = if (not(available) or owner == 0) 0
                  else smaller(delta, if (split) remaining else expiry)
    val resume = if (available and split) inputAt else delta
    val resumeEnd = if (available and split) smaller(delta, expiry) else delta
    all {
      remaining' = left,
      down' = if (eventAt < 0 or kind == 0 or kind == 3) down else kind == 1,
      owner' = if (left > 0) window else 0,
      correct' = and {
        renewed == (eventAt >= 0 and (kind == 0 or kind == 2 or (kind == 1 and not(down)))),
        0 <= prevEnd, prevEnd <= resume, resume <= resumeEnd, resumeEnd <= delta,
        left == (if (not(available)) 0 else if (renewed)
                 positive(timeout - (delta - inputAt)) else positive(remaining - delta)),
        // Independent oracle: count exactly the union of the two input leases.
        (0.to(delta - 1)).forall(t =>
          (t < prevEnd or (resume <= t and t < resumeEnd)) ==
          (available and (t < remaining or
            (renewed and inputAt <= t and t < inputAt + timeout)))),
        not(renewed) or inputAt <= remaining or prevEnd <= remaining,
        remaining > 0 or prevEnd == 0,
      }
    }
  }
  action step = poll(false)
  action legacy = poll(true)
  val safe = correct and remaining >= 0 and remaining <= timeout
             and ((owner == 0) == (remaining == 0))
}
