import AxectlFormal.FleetControl

/-!
# Firmware and AxeOS updates, `update_firmware` and `update_axeos` in `src/api/client.rs`

Both post `{"url": "..."}` as JSON (client.rs:359 and 398) to `/api/system/OTA` and
`/api/system/OTAWWW`. The finding A1 is that these endpoints take the image itself as the request
body and write it to flash. The firmware source was not available for this work, so that is an
assumption here, written as `RawEndpoint`.
-/

namespace Axectl.Rust.Ota

abbrev Bytes := List UInt8

def ascii (s : String) : Bytes := s.toList.map fun c => UInt8.ofNat c.toNat

/-- The body axectl posts for a URL. `text` is the URL as `serde_json` escapes it; nothing below
depends on the escaping. -/
def jsonBody (text : Bytes) : Bytes := ascii "{\"url\":\"" ++ text ++ ascii "\"}"

/-- First byte of an ESP application image (`ESP_IMAGE_HEADER_MAGIC`). -/
def espMagic : UInt8 := 0xE9

def hasMagic (image : Bytes) : Bool := image.head? == some espMagic

/-- An endpoint that writes the request body to flash as it is. The result is what the partition
holds afterwards. -/
def RawEndpoint (body : Bytes) : Bytes := body

/-- **Gap (A1).** The JSON body never starts like a firmware image, for any URL. -/
theorem json_is_never_firmware (text : Bytes) :
    hasMagic (RawEndpoint (jsonBody text)) = false := by
  simp [RawEndpoint, jsonBody, hasMagic, ascii, espMagic]

/-- **Gap (A1).** So an endpoint that stores the body as it is never ends up with the image the
user meant, unless that image starts with `{`. -/
theorem json_never_stores_the_image {image : Bytes} (h : image.head? ≠ some 0x7B) (text : Bytes) :
    RawEndpoint (jsonBody text) ≠ image := by
  rintro rfl
  exact h (by simp [RawEndpoint, jsonBody, ascii])

/-- Both commands send that request to every device they select, and no check of the URL or the
device refuses them. The only thing in the way is the prompt of `axectl bulk` in text mode without
`--force` (`confirmed`, bulk.rs:157). `axectl control` and `bulk --format json` do not ask. -/
theorem update_commands_always_send (url : String) (e : DeviceEnv) :
    single (.firmware url) e = [.ota url] ∧ single (.axeos url) e = [.otaWww url] := ⟨rfl, rfl⟩

end Axectl.Rust.Ota

namespace Axectl.Spec.Ota

open Axectl.Rust Axectl.Rust.Ota

/-! ## Target, first step: refuse -/

/-- The actions as they should be until uploads work: updates are refused before any request. -/
def perDevice : Action → Option (DeviceEnv → List Http)
  | .firmware _ | .axeos _ => none
  | act => Rust.perDevice act

def Http.flashes : Http → Bool
  | .ota _ | .otaWww _ => true
  | _ => false

theorem deviceWrite_never_flashes {mk : Obj → Option Obj} {restart : Bool} {e : DeviceEnv}
    {r : Http} (h : r ∈ deviceWrite mk restart e) : Http.flashes r = false := by
  unfold deviceWrite at h
  rcases List.mem_cons.1 h with rfl | h
  · rfl
  · split at h
    · simp at h
    · split at h
      · simp at h
      · rcases List.mem_append.1 h with h | h
        · rw [(List.mem_replicate.1 h).2]; rfl
        · split at h
          · rcases List.mem_cons.1 h with rfl | h
            · rfl
            · split at h
              · split at h
                · rw [List.mem_singleton.1 h]; rfl
                · simp at h
              · simp at h
          · simp at h

/-- **A1 target.** With the refusal, no action sends anything to a flash endpoint. -/
theorem refusal_never_flashes {act : Action} {f : DeviceEnv → List Http}
    (hf : perDevice act = some f) {e : DeviceEnv} {r : Http} (h : r ∈ f e) :
    Http.flashes r = false := by
  cases act <;> simp only [perDevice, Rust.perDevice, reduceCtorEq, Option.some.injEq,
    Option.map_eq_some_iff] at hf
  case restart => subst hf; rw [List.mem_singleton.1 h]; rfl
  case wifiScan => subst hf; rw [List.mem_singleton.1 h]; rfl
  case showConfig => subst hf; rw [List.mem_singleton.1 h]; rfl
  case setFan => obtain ⟨_, _, rfl⟩ := hf; exact deviceWrite_never_flashes h
  case updateSettings => obtain ⟨_, _, rfl⟩ := hf; exact deviceWrite_never_flashes h
  case bitcoinAddress =>
    split at hf
    · simp only [Option.some.injEq] at hf; subst hf; exact deviceWrite_never_flashes h
    · simp at hf

/-- The other actions are not affected. -/
theorem refusal_keeps_other_actions {act : Action} (h1 : ∀ u, act ≠ .firmware u)
    (h2 : ∀ u, act ≠ .axeos u) : perDevice act = Rust.perDevice act := by
  cases act <;> first | rfl | exact absurd rfl (h1 _) | exact absurd rfl (h2 _)

/-! ## Target, second step: upload the image -/

inductive Partition where
  | firmware
  | www
  deriving DecidableEq

/-- How the endpoint reads the body. This has to be known for the firmware on the device. -/
inductive Format where
  | raw
  | multipart (header trailer : Bytes)

def Format.encode : Format → Bytes → Bytes
  | .raw, image => image
  | .multipart header trailer, image => header ++ image ++ trailer

def Format.decode : Format → Bytes → Bytes
  | .raw, body => body
  | .multipart header trailer, body =>
      (body.drop header.length).take (body.length - header.length - trailer.length)

/-- An upload of `image`, or nothing. `digestOk` compares the image with a digest from the
release. -/
def upload (part : Partition) (fmt : Format) (capacity : Nat) (digestOk : Bytes → Bool)
    (image : Bytes) : List (Partition × Bytes) :=
  if image ≠ [] ∧ image.length ≤ capacity ∧ digestOk image = true ∧
      (part = .firmware → hasMagic image = true)
  then [(part, fmt.encode image)] else []

/-- **A1 target.** Whatever is posted was checked, and an endpoint that reads the format it was
sent in stores exactly the image, which fits. -/
theorem upload_stores_exact_image {part p : Partition} {fmt : Format} {capacity : Nat}
    {digestOk : Bytes → Bool} {image body : Bytes}
    (h : (p, body) ∈ upload part fmt capacity digestOk image) :
    p = part ∧ fmt.decode body = image ∧ image.length ≤ capacity ∧ digestOk image = true ∧
      (part = .firmware → hasMagic image = true) := by
  unfold upload at h
  split at h
  · rename_i hc
    simp only [List.mem_singleton, Prod.mk.injEq] at h
    obtain ⟨rfl, rfl⟩ := h
    refine ⟨rfl, ?_, hc.2⟩
    cases fmt with
    | raw => rfl
    | multipart a b =>
      have : (a ++ (image ++ b)).length - a.length - b.length = image.length := by
        simp only [List.length_append]; omega
      simp only [Format.decode, Format.encode, List.append_assoc, this, List.drop_left,
        List.take_left]
  · simp at h

/-- **A1 target.** The old JSON body is never posted as firmware. -/
theorem json_is_never_uploaded (fmt : Format) (capacity : Nat) (digestOk : Bytes → Bool)
    (text : Bytes) : upload .firmware fmt capacity digestOk (jsonBody text) = [] := by
  have : hasMagic (jsonBody text) = false := json_is_never_firmware text
  simp [upload, this]

/-- **Design constraint.** Raw and multipart are not interchangeable. An endpoint that stores the
body as it is stores the multipart header too, so the image is wrong. -/
theorem multipart_breaks_raw_endpoint {header trailer image : Bytes} (h : header ≠ []) :
    RawEndpoint ((Format.multipart header trailer).encode image) ≠ image := by
  intro he
  have := congrArg List.length he
  simp only [RawEndpoint, Format.encode, List.length_append] at this
  have := List.length_pos_iff.2 h
  omega

/-- **Design constraint.** The first byte does not protect against a download that was cut off:
every non-empty beginning of an image passes that check. A digest or length is needed. -/
theorem magic_accepts_truncated_image {image : Bytes} (h : hasMagic image = true) {n : Nat}
    (hn : 0 < n) : hasMagic (image.take n) = true := by
  match image, n with
  | [], _ => simp [hasMagic] at h
  | _ :: _, n + 1 => simpa [hasMagic] using h

end Axectl.Spec.Ota
