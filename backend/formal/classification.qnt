// quint verify classification.qnt --backend tlc --invariant safe
// One closed segment. Reservation is in memory, only results are durable.
// A changed input or revoked consent invalidates the outstanding response.
module classification {
  var consent: bool
  var result: str
  var flight: str
  var corrected: bool
  var writes: int
  var valid: bool

  action init = all {
    consent' = false, result' = "pending", flight' = "none",
    corrected' = false, writes' = 0, valid' = true
  }

  action transition(unguarded: bool): bool = {
    nondet event = Set("toggle", "start", "success", "failure", "manual", "changed", "restart").oneOf()
    val start = event == "start" and consent and flight == "none"
                and (result == "pending" or result == "retry")
    val finish = flight != "none" and (event == "success" or event == "failure")
    val accept = finish and (unguarded or (flight == "current" and consent and result != "manual"))
    val manual = event == "manual"
    val reset = event == "changed" and result != "manual"
    all {
      consent' = if (event == "toggle") not(consent) else consent,
      flight' = if (start) "current"
                else if (finish or event == "restart") "none"
                else if (flight != "none" and (reset or event == "toggle")) "stale"
                else flight,
      result' = if (manual) "manual" else if (reset) "pending"
                else if (accept) (if (event == "success") "automatic" else "retry")
                else result,
      corrected' = (corrected or manual),
      writes' = if (reset) 0 else if (accept and event == "success") writes + 1 else writes,
      valid' = ((not(accept) or (consent and flight == "current" and not(corrected)))
               and (not(start) or (consent and flight == "none" and writes == 0)))
    }
  }
  action step = transition(false)
  action unsafeStep = transition(true)
  val safe = valid and writes <= 1 and (not(corrected) or result == "manual")
             and (result != "automatic" or writes == 1)
}
