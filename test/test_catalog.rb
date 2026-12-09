# frozen_string_literal: true

require_relative "helper"
require "date"

# update_catalog.rb se dá načíst bez spuštění (main je za `__FILE__` guardem).
load_script("../bin/update_catalog.rb")

class TestCatalogHelpers < Minitest::Test
  def rec(id, last_status_at: nil, verified: nil, family: nil)
    r = { "id" => id, "last_status_at" => last_status_at }
    r["last_verified_at"] = verified if verified
    r["family"] = family if family
    r
  end

  def days_ago(n)
    (Date.today - n).to_s
  end

  # Chybějící last_status_at znamená „účet nikdy nic nepublikoval" — ne chybu
  # sběru. Kdyby se to četlo obráceně, tvářil by se jako čerstvě aktivní.
  def test_never_posted_is_not_active
    assert_nil days_since_post(rec("a@x.cz"))
    refute active?(rec("a@x.cz"))
    assert_equal :silent, refresh_tier(rec("a@x.cz"))
  end

  def test_activity_window
    assert active?(rec("a@x.cz", last_status_at: days_ago(1)))
    assert active?(rec("a@x.cz", last_status_at: days_ago(ACTIVE_DAYS)))
    refute active?(rec("a@x.cz", last_status_at: days_ago(ACTIVE_DAYS + 1)))
  end

  def test_broken_date_does_not_blow_up
    assert_nil days_since_post(rec("a@x.cz", last_status_at: "nesmysl"))
    refute active?(rec("a@x.cz", last_status_at: "nesmysl"))
  end

  def test_refresh_tiers
    assert_equal :active,  refresh_tier(rec("a@x.cz", last_status_at: days_ago(10)))
    assert_equal :dormant, refresh_tier(rec("a@x.cz", last_status_at: days_ago(200)))
    assert_equal :silent,  refresh_tier(rec("a@x.cz", last_status_at: days_ago(400)))
  end

  def test_active_accounts_refresh_every_run
    r = rec("a@x.cz", last_status_at: days_ago(1), verified: Date.today.to_s)
    assert due_for_refresh?(r), "aktivní účet se obnovuje vždy, i když byl ověřen dnes"
  end

  def test_dormant_accounts_wait_for_their_interval
    fresh = rec("a@x.cz", last_status_at: days_ago(200), verified: days_ago(1))
    due   = rec("a@x.cz", last_status_at: days_ago(200), verified: days_ago(REFRESH_DORMANT))
    refute due_for_refresh?(fresh)
    assert due_for_refresh?(due)
  end

  def test_records_without_a_verification_stamp_are_always_due
    assert due_for_refresh?(rec("a@x.cz", last_status_at: days_ago(400))),
           "záznam z doby před značkou se musí obnovit, jinak by čekal navždy"
  end

  # Dedup drží živý záznam, ne ten mrtvý — jinak by migrovaný účet nebo duplicita
  # lišící se velikostí písmen mohly přepsat aktuální data starými.
  def test_dedup_is_case_insensitive_and_keeps_the_liveliest
    out = dedup_by_id([
                        rec("Franta@x.cz", last_status_at: "2026-01-01"),
                        rec("franta@x.cz", last_status_at: "2026-07-01"),
                        rec("jiny@x.cz",   last_status_at: "2026-05-01")
                      ])
    assert_equal 2, out.size
    franta = out.find { |r| r["id"].downcase == "franta@x.cz" }
    assert_equal "2026-07-01", franta["last_status_at"]
  end

  # Sonnet 5.5 umí odmítnout (stop_reason "refusal", bez textu). V logu to nesmí
  # vypadat jako rozbitý JSON — řeší se jinak (prompt, ne parser).
  def test_refusal_is_reported_as_refusal_not_parse_error
    assert_match(/odmítnuto/, ai_failure_reason(stop_reason: "refusal"))
    assert_equal "parse_error", ai_failure_reason(stop_reason: "end_turn")
  end

  def test_dedup_prefers_the_earlier_record_on_a_tie
    out = dedup_by_id([
                        rec("a@x.cz", last_status_at: "2026-07-01", family: "prvni"),
                        rec("a@x.cz", last_status_at: "2026-07-01", family: "druhy")
                      ])
    assert_equal 1, out.size
    assert_equal "prvni", out.first["family"], "při shodě zůstává kurátorovaný (dřívější) záznam"
  end

  def test_dedup_keeps_a_dated_record_over_one_that_never_posted
    out = dedup_by_id([rec("a@x.cz"), rec("a@x.cz", last_status_at: "2026-07-01")])
    assert_equal 1, out.size
    assert_equal "2026-07-01", out.first["last_status_at"]
  end

  def test_dedup_preserves_order
    out = dedup_by_id([rec("b@x.cz"), rec("a@x.cz"), rec("c@x.cz")])
    assert_equal %w[b@x.cz a@x.cz c@x.cz], out.map { |r| r["id"] }
  end

  # Cíl migrace se čte z pole `moved`; když v něm chybí doména, dopočítá se z URL.
  def test_moved_target
    assert_equal "novy@jiny.cz", moved_target("moved" => { "acct" => "novy@jiny.cz" })
    assert_equal "novy@jiny.cz", moved_target("moved" => { "acct" => "novy", "url" => "https://jiny.cz/@novy" })
    assert_equal "novy@jiny.cz", moved_target("moved" => { "acct" => "Novy@Jiny.cz" })
    assert_nil moved_target({})
    assert_nil moved_target("moved" => { "acct" => "bezdomeny" })
  end

  # PUBLIC_KEYS teď žije v lib/catalog.rb (sdílí ho cache_avatars.rb) — testuje se
  # v test_catalog_publish.rb. Tady jen ověříme, že alias pořád ukazuje tam.
  def test_public_keys_come_from_the_shared_module
    assert_same Catalog::PUBLIC_KEYS, PUBLIC_KEYS
  end
end

# Pixelfed `last_status_at` nevrací vůbec (nil i při stovkách postů), takže jeho
# účty platily za „nikdy nepsal" a v Účtech se neukázaly, i když týdně přidávaly
# příspěvky (24. 9. 2026: 11 účtů z pixelfed.cz, 2 s posts_week > 0).
class TestInferredLastStatus < Minitest::Test
  TODAY = Date.new(2026, 9, 24)

  def test_missing_date_with_new_posts_means_posted_today
    assert_equal "2026-09-24", inferred_last_status({ "last_status_at" => nil }, 5, today: TODAY)
  end

  def test_missing_date_without_new_posts_stays_unknown
    assert_nil inferred_last_status({ "last_status_at" => nil }, 0, today: TODAY)
    assert_nil inferred_last_status({ "last_status_at" => nil }, nil, today: TODAY)
    assert_nil inferred_last_status({ "last_status_at" => nil }, -3, today: TODAY), "smazané posty nejsou aktivita"
  end

  def test_api_date_always_wins
    assert_nil inferred_last_status({ "last_status_at" => "2026-09-01T00:00:00.000Z" }, 5, today: TODAY),
               "Mastodon datum dodá, dopočet se nesmí plést do cesty"
  end
end

# CZ/SK síto před placenou AI. Třetí stupeň (diakritika) pouštěl jazyky, které
# mají š, ž, č taky — 25. 9. 2026 prošly dva lotyšské účty.
class TestCzskSieve < Minitest::Test
  def statuses(lang, text)
    [{ "language" => lang, "content" => "<p>#{text}</p>" }] * 3
  end

  LATVIAN = "Šodien žurnālisti čakli strādā, šī ziņa ir čaklāka."
  ENGLISH_WITH_CZECH = "Dnes píšu anglicky, ale říkám: děkuji, přátelé, žijeme."

  def test_latvian_posts_with_shared_diacritics_are_rejected
    refute looks_czsk?("toot.lv", { "note" => "" }, statuses("lv", LATVIAN))
  end

  def test_other_lookalike_languages_are_rejected_too
    %w[lt et sl hr sr bs].each do |lang|
      refute looks_czsk?("mastodon.social", { "note" => "" }, statuses(lang, LATVIAN)), lang
    end
  end

  def test_czech_diacritics_still_rescue_an_account_posting_in_english
    assert looks_czsk?("mastodon.social", { "note" => "" }, statuses("en", ENGLISH_WITH_CZECH))
  end

  def test_unknown_language_falls_back_to_diacritics
    assert looks_czsk?("mastodon.social", { "note" => "" }, statuses(nil, ENGLISH_WITH_CZECH))
    refute looks_czsk?("mastodon.social", { "note" => "" }, statuses(nil, "plain english only"))
  end

  def test_czsk_instance_and_czsk_language_win_regardless
    assert looks_czsk?("witter.cz", { "note" => "" }, statuses("lv", LATVIAN))
    assert looks_czsk?("mastodon.social", { "note" => "" }, statuses("sk", "Dobrý deň"))
  end
end
