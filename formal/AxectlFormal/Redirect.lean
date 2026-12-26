import AxectlFormal.FleetControl

/-!
# HTTP redirects, `src/api/client.rs`

`AxeOsClient::with_timeout` (client.rs:35) sets no redirect policy, so reqwest follows up to ten
redirects, to any host. The rules for the method and the body are those of the locked versions,
reqwest 0.12.28 and tower-http 0.6.11 (`follow_redirect/mod.rs`).

The theorems in `Client.lean` and `FleetControl.lean` are about the requests axectl starts. Here
is where they end up.
-/

namespace Axectl.Rust.Redirect

inductive Method where
  | get
  | post
  | patch
  deriving DecidableEq

inductive Body where
  | settings (o : Obj)
  | url (u : String)
  deriving DecidableEq

structure Req where
  method : Method
  path : String
  body : Option Body
  deriving DecidableEq

/-- The request as client.rs sends it. -/
def wire : Http → Req
  | .getInfo => ⟨.get, "/api/system/info", none⟩
  | .patch b => ⟨.patch, "/api/system", some (.settings b)⟩
  | .restart => ⟨.post, "/api/system/restart", none⟩
  | .wifiScan => ⟨.get, "/api/system/wifi/scan", none⟩
  | .ota u => ⟨.post, "/api/system/OTA", some (.url u)⟩
  | .otaWww u => ⟨.post, "/api/system/OTAWWW", some (.url u)⟩

inductive Status where
  /-- 301 or 302. -/
  | movedOrFound
  /-- 303. -/
  | seeOther
  /-- 307 or 308. -/
  | sameRequest
  deriving DecidableEq

inductive Answer where
  | final (success : Bool)
  | redirect (status : Status) (host path : String)

/-- What each host answers to a request. -/
abbrev Net := String → Req → Answer

/-- The request after a redirect. A `PATCH` keeps its method and body after 301 and 302. -/
def follow (st : Status) (path : String) (r : Req) : Req :=
  match st with
  | .movedOrFound => if r.method = .post then ⟨.get, path, none⟩ else { r with path }
  | .seeOther => ⟨.get, path, none⟩
  | .sameRequest => { r with path }

/-- Send a request, following at most `limit` redirects. Returns every request that reached a host,
as (host, request), and whether the caller sees success. A redirect that is not followed is a 3xx
answer or an error, and `is_success()` is false for both. -/
def send (net : Net) : (limit : Nat) → String → Req → List (String × Req) × Bool
  | limit, host, r => match net host r with
    | .final ok => ([(host, r)], ok)
    | .redirect st host' path => match limit with
      | 0 => ([(host, r)], false)
      | n + 1 =>
        let next := send net n host' (follow st path r)
        ((host, r) :: next.1, next.2)

/-- `Policy::default()`. -/
def defaultLimit : Nat := 10

/-- **Gap.** A miner that answers a settings write with a 301, 302, 307 or 308 passes the whole
write on to any host it names, and axectl reports the answer of that host. -/
theorem settings_follow_redirect {net : Net} {miner other path : String} {st : Status} {b : Obj}
    (hst : st ≠ .seeOther) (h1 : net miner (wire (.patch b)) = .redirect st other path)
    (h2 : net other ⟨.patch, path, some (.settings b)⟩ = .final true) :
    send net defaultLimit miner (wire (.patch b)) =
      ([(miner, wire (.patch b)), (other, ⟨.patch, path, some (.settings b)⟩)], true) := by
  cases st with
  | seeOther => exact absurd rfl hst
  | movedOrFound | sameRequest =>
    simp only [defaultLimit, send, h1]
    simp [follow, wire] at h2 ⊢
    simp [h2]

/-- **Gap.** A restart is passed on by a 307 or 308. -/
theorem restart_follows_redirect {net : Net} {miner other : String}
    (h1 : net miner (wire .restart) = .redirect .sameRequest other "/api/system/restart")
    (h2 : net other (wire .restart) = .final true) :
    send net defaultLimit miner (wire .restart) =
      ([(miner, wire .restart), (other, wire .restart)], true) := by
  have hf : follow .sameRequest "/api/system/restart" (wire .restart) = wire .restart := rfl
  simp only [defaultLimit, send, h1, hf]
  simp [h2]

/-- **Gap.** Discovery is misled too: a host that redirects to a miner passes `health_check`, so it
is listed under its own address as if it were that miner. -/
theorem redirecting_host_looks_like_a_miner {net : Net} {host miner : String}
    (h1 : net host (wire .getInfo) = .redirect .movedOrFound miner "/api/system/info")
    (h2 : net miner (wire .getInfo) = .final true) :
    (send net defaultLimit host (wire .getInfo)).2 = true := by
  have hf : follow .movedOrFound "/api/system/info" (wire .getInfo) = wire .getInfo := by
    simp [follow, wire]
  simp only [defaultLimit, send, h1, hf]
  simp [h2]

/-- One request reaches at most eleven hosts. -/
theorem at_most_eleven_hosts (net : Net) (host : String) (r : Req) :
    (send net defaultLimit host r).1.length ≤ 11 := by
  have : ∀ limit host r, (send net limit host r).1.length ≤ limit + 1 := by
    intro limit
    induction limit with
    | zero => intro host r; unfold send; split <;> simp
    | succ n ih =>
      intro host r
      unfold send
      split
      · simp
      · simpa using ih _ _
  exact this defaultLimit host r

/-- Everything that reaches a host for a list of requests, each given as (address, request). -/
def delivered (net : Net) (limit : Nat) (reqs : List (String × Http)) : List (String × Req) :=
  reqs.flatMap fun p => (send net limit p.1 (wire p.2)).1

end Axectl.Rust.Redirect

namespace Axectl.Spec.Redirect

open Axectl.Rust Axectl.Rust.Redirect

/-! ## Target: `Policy::none()` -/

def limit : Nat := 0

/-- **Target.** One request reaches one host, the one it was meant for, whatever it answers. -/
theorem reaches_only_its_target (net : Net) (host : String) (r : Req) :
    (send net limit host r).1 = [(host, r)] := by
  unfold send limit
  split <;> rfl

/-- A redirect is a failure, so no caller mistakes it for a write that worked. -/
theorem redirect_is_failure {net : Net} {host other path : String} {st : Status} {r : Req}
    (h : net host r = .redirect st other path) : (send net limit host r).2 = false := by
  unfold send limit
  simp [h]

/-- Answers that are not redirects are seen as before. -/
theorem other_answers_unchanged {net : Net} {host : String} {r : Req} {ok : Bool}
    (h : net host r = .final ok) (n : Nat) : send net n host r = send net limit host r := by
  unfold send
  simp [h]

/-- **Target.** Requests reach exactly the hosts they were addressed to. This turns
`bulk_touches_only_selected` into a statement about the network. -/
theorem delivered_exactly (net : Net) (reqs : List (String × Http)) :
    delivered net limit reqs = reqs.map fun p => (p.1, wire p.2) := by
  induction reqs with
  | nil => rfl
  | cons p t ih =>
    simp only [delivered, List.flatMap_cons, reaches_only_its_target, List.map_cons] at *
    rw [ih]
    rfl

/-- **Target.** Every host that `axectl bulk` contacts is an online cached device that the flags
selected, whatever the devices answer. -/
theorem bulk_reaches_only_selected {cache : List Device} {act : Action} {o : Opts}
    {env : String → DeviceEnv} (net : Net) {p : String × Req}
    (h : p ∈ delivered net limit (bulk cache act o env)) :
    ∃ d ∈ cache, d.ip = p.1 ∧ d.online = true ∧
      (o.all = true ∨ d.type ∈ o.types ∨ d.ip ∈ o.ips) := by
  rw [delivered_exactly] at h
  obtain ⟨q, hq, rfl⟩ := List.mem_map.1 h
  exact bulk_touches_only_selected hq

end Axectl.Spec.Redirect
