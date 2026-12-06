require_relative "../test_helper"
require_relative "../address_generators"
require_relative "../photo_card"

require "digest"
require "fileutils"
require "pathname"
require "tmpdir"

require "hegel"
require "sequel"

require "pro_tacts/store"
require "pro_tacts/vcard"

class StoreTest < Minitest::Test
  include Hegel::Syntax::Methods
  include Sentry::TestHelper
  include SentryMessages
  include AddressGenerators

  AIDEN = "BEGIN:VCARD\r\nVERSION:3.0\r\nFN:Aiden\r\nUID:aiden\r\nEND:VCARD\r\n"
  # The no-year birthday line as macOS writes it — the shape the
  # captured picture cards carry above their PHOTO trio.
  APPLE_NO_YEAR = "BDAY;X-APPLE-OMIT-YEAR=1604:1604-01-01" #: String
  # UTC ISO 8601 to the millisecond, which is what SQLite is asked for.
  TIMESTAMP = /\A\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d\.\d{3}Z\z/
  ZED = "BEGIN:VCARD\r\nVERSION:3.0\r\nFN:Zed\r\nUID:znorth\r\nEND:VCARD\r\n"
  # The id a macOS create mints into both the URI and the card's UID.
  UUID = "AB12C345-6789-0DEF-1234-567890ABCDEF" #: String
  UUID_CARD = "BEGIN:VCARD\r\nVERSION:3.0\r\nFN:Aiden\r\nUID:#{UUID}\r\nEND:VCARD\r\n" #: String

  # A store on disk rather than in memory: WAL, the busy timeout, and
  # reopening a database are all part of what is under test.
  def with_store(cards = {})
    Dir.mktmpdir do |dir|
      ProTacts::Store.connect(Pathname.new(dir) / "contacts.db") do |store|
        cards.each do |id, card|
          store.put(id, vcard(card))
        end
        yield store
      end
    end
  end

  # A write takes the card, not its bytes: the store is handed the
  # reading its caller already made (Store#put), and the constants
  # here are the bytes a client would submit.
  def vcard(bytes) = ProTacts::VCard.new(bytes)

  # The store's reports land in the transport this pins for the test;
  # teardown clears it so nothing carries into the next one.
  def setup
    setup_sentry
  end

  def teardown
    teardown_sentry_test
  end

  ## Cards

  def test_a_stored_card_comes_back_byte_for_byte
    with_store({"aiden" => AIDEN}) do |store|
      assert_equal AIDEN, store.contact("aiden").vcard.to_s
    end
  end

  def test_contacts_are_listed_by_id
    with_store({"znorth" => ZED, "aiden" => AIDEN}) do |store|
      assert_equal %w[aiden znorth], store.contacts.map { it.id }
    end
  end

  def test_an_empty_store_lists_no_contacts
    with_store do
      assert_empty it.contacts
    end
  end

  def test_a_missing_contact_is_nil
    with_store do
      assert_nil it.contact("nobody")
    end
  end

  ## Pictures

  # The sizing case, byte for byte: a photo card is 338 KB — most of
  # it the PHOTO property's base64 folds — and the store's verbatim
  # design means every fold comes back out exactly as it arrived. The
  # memoji shape exercises the one physical line that runs 1,683
  # octets.
  def test_a_photo_card_round_trips_byte_for_byte
    with_store({}) do |store|
      store.put("ada", vcard(PhotoCard.photo("ada")))

      assert_equal PhotoCard.photo("ada"), store.contact("ada").vcard.to_s
    end
  end

  def test_a_memoji_card_round_trips_byte_for_byte
    with_store({}) do |store|
      store.put("ada", vcard(PhotoCard.memoji("ada")))

      assert_equal PhotoCard.memoji("ada"), store.contact("ada").vcard.to_s
    end
  end

  # The captured writes carry their BDAY above the picture trio, so
  # the birthday's move to the model and back is the one difference a
  # picture card sees: the PHOTO line, folds and all, is untouched.
  def test_a_photo_card_moves_only_its_birthday
    submitted = PhotoCard.photo("ada", extra: [APPLE_NO_YEAR])
    expected = PhotoCard.photo("ada").sub("END:VCARD\r\n", "#{APPLE_NO_YEAR}\r\nEND:VCARD\r\n")

    with_store({}) do |store|
      store.put("ada", vcard(submitted))

      assert_equal expected, store.contact("ada").vcard.to_s
    end
  end

  ## UIDs

  # The read behind the no-uid-conflict precondition (RFC 6352 section
  # 6.3.2.1).
  def test_the_card_holding_a_uid_is_found_by_it
    with_store({"aiden" => AIDEN}) do |store|
      assert_equal "aiden", store.card_id_with_uid("aiden")
    end
  end

  def test_a_uid_no_card_holds_finds_no_owner
    with_store({"aiden" => AIDEN}) do |store|
      assert_nil store.card_id_with_uid("znorth")
    end
  end

  # The lookup runs through the index, whose name column ignores case.
  def test_a_lowercase_uid_property_is_found
    lowercase = "BEGIN:VCARD\r\nVERSION:3.0\r\nFN:Aiden\r\nuid:aiden\r\nEND:VCARD\r\n"

    with_store({"aiden" => lowercase}) do |store|
      assert_equal "aiden", store.card_id_with_uid("aiden")
    end
  end

  def test_putting_the_same_id_replaces_the_card
    with_store({"aiden" => AIDEN}) do |store|
      updated = AIDEN.sub("Aiden", "Aiden Smith")
      store.put("aiden", vcard(updated))

      assert_equal [updated], store.contacts.map { it.vcard.to_s }
    end
  end

  def test_the_etag_comes_from_the_card
    with_store({"aiden" => AIDEN}) do |store|
      assert_equal ProTacts::Contact.etag_for(AIDEN), store.contact("aiden").etag
    end
  end

  # Nothing stores an etag beside a card, so there is no second copy to
  # fall out of step: change the bytes behind the store's back and the
  # etag follows them, because it was never anything but their hash.
  def test_an_etag_cannot_drift_from_its_card
    with_store({"aiden" => AIDEN}) do |store|
      refute_includes database(store)[:cards].columns, :etag

      updated = AIDEN.sub("Aiden", "Aiden Smith")
      database(store)[:cards].where(id: "aiden").update(vcard: updated)

      assert_equal ProTacts::Contact.etag_for(updated), store.contact("aiden").etag
    end
  end

  def test_an_id_that_could_not_be_served_is_refused
    with_store do |store|
      assert_raises(ArgumentError) { store.put("John Smith", vcard(AIDEN)) }
      assert_empty store.contacts
    end
  end

  def test_a_card_survives_reopening_the_database
    Dir.mktmpdir do |dir|
      path = Pathname.new(dir) / "contacts.db"
      ProTacts::Store.connect(path) do
        it.put("aiden", vcard(AIDEN))
      end

      ProTacts::Store.connect(path) do |store|
        assert_equal AIDEN, store.contact("aiden").vcard.to_s
      end
    end
  end

  # The store's contract is UTF-8, and the adapter enforces it: the
  # sqlite3 gem encodes every bound value to UTF-8, so a binary-flagged
  # string with a byte above 7 bits raises at the bind — loudly, at the
  # contract violation, rather than being quietly relabelled here. The
  # route is where Rack's binary becomes text (Web#write_card).
  def test_binary_bytes_above_ascii_raise_at_the_bind
    accented = AIDEN.sub("Aiden", "Aiden Åberg")

    with_store({"aiden" => AIDEN}) do |store|
      assert_raises(Encoding::UndefinedConversionError) do
        store.put("aiden".b, vcard(accented.b))
      end

      # Pure ASCII carries no such byte, so a binary-flagged id still
      # finds its row.
      assert_equal AIDEN, store.contact("aiden".b).vcard.to_s
    end
  end

  ## The collection's content tag

  def test_the_ctag_is_stable_across_reads
    with_store({"aiden" => AIDEN}) do |store|
      assert_equal store.ctag, store.ctag
    end
  end

  def test_the_ctag_moves_with_a_cards_content
    with_store({"aiden" => AIDEN}) do |store|
      before = store.ctag
      store.put("aiden", vcard(AIDEN.sub("Aiden", "Aiden Smith")))

      refute_equal before, store.ctag
    end
  end

  # The ctag is the change log's sequence, so it moves forward on a
  # removal too. A membership hash would return to an earlier value,
  # and a client that saw it would miss the change.
  def test_the_ctag_moves_on_a_removal_and_never_returns
    with_store({"aiden" => AIDEN}) do |store|
      alone = store.ctag

      store.put("znorth", vcard(ZED))
      refute_equal alone, store.ctag

      store.delete("znorth")
      refute_equal alone, store.ctag
    end
  end

  ## The database a sync token names

  def test_the_databases_id_is_the_digest_of_its_first_change
    with_store({"aiden" => AIDEN}) do |store|
      stamp = database(store)[:changes].where(sequence: 1).sole.fetch(:created_at)

      assert_equal Digest::SHA256.hexdigest(stamp)[0, 16], store.database_id
    end
  end

  def test_the_databases_id_survives_reopening
    Dir.mktmpdir do |dir|
      path = Pathname.new(dir) / "contacts.db"
      ids = Array.new(2) {
        ProTacts::Store.connect(path) { |store| store.database_id }
      }

      assert_equal ids.first, ids.last
    end
  end

  # The digest's entropy is the first write's moment, so two databases
  # seeded alike differ by their stamps — a reseed and a restore, both
  # moments apart. Two stores in one test can land inside the same
  # millisecond, so this seeds a different first card: the digest then
  # answers the difference whatever the clock did.
  def test_two_databases_answer_different_ids
    ids = [AIDEN, ZED].map { |card|
      Dir.mktmpdir do |dir|
        ProTacts::Store.connect(Pathname.new(dir) / "contacts.db") do |store|
          store.put("first", vcard(card))
          store.database_id
        end
      end
    }

    refute_equal ids.first, ids.last
  end

  # The empty book's edge: an empty log digests nothing, so its token
  # 410s once after the first card lands — a resync of nothing.
  def test_an_empty_book_answers_an_id_until_its_first_card_lands
    with_store do |store|
      empty = store.database_id
      assert_match(/\A\h{16}\z/, empty)

      store.put("aiden", vcard(AIDEN))
      refute_equal empty, store.database_id
    end
  end

  ## Timestamps

  def test_a_stored_card_is_stamped
    with_store({"aiden" => AIDEN}) do |store|
      row = card_row(store, "aiden")

      assert_match TIMESTAMP, row.fetch(:created_at)
      assert_equal row.fetch(:created_at), row.fetch(:updated_at)
    end
  end

  def test_replacing_a_card_moves_updated_at_and_leaves_created_at
    with_store({"aiden" => AIDEN}) do |store|
      first = card_row(store, "aiden")
      sleep 0.002 # the stamp has millisecond resolution
      store.put("aiden", vcard(AIDEN.sub("Aiden", "Aiden Smith")))
      second = card_row(store, "aiden")

      assert_equal first.fetch(:created_at), second.fetch(:created_at)
      assert_operator second.fetch(:updated_at), :>, first.fetch(:updated_at)
    end
  end

  # A card written back unchanged is still a write, so it is still
  # touched: updated_at is when the store last accepted a card, not when
  # the bytes last differed.
  def test_storing_the_same_card_again_still_touches_it
    with_store({"aiden" => AIDEN}) do |store|
      before = card_row(store, "aiden").fetch(:updated_at)
      sleep 0.002
      store.put("aiden", vcard(AIDEN))

      assert_operator card_row(store, "aiden").fetch(:updated_at), :>, before
    end
  end

  def test_contacts_by_recency_orders_newest_first
    with_store({"aiden" => AIDEN}) do |store|
      sleep 0.002
      store.put("znorth", vcard(ZED))

      assert_equal %w[znorth aiden], store.contacts_by_recency.map { it.contact.id }
    end
  end

  # The newest few, and the ones a search found, each still newest
  # first: the two narrowings the search and the dashboard read.
  def test_contacts_by_recency_narrows_to_a_limit_or_to_ids
    with_store({"aiden" => AIDEN}) do |store|
      sleep 0.002
      store.put("znorth", vcard(ZED))

      assert_equal %w[znorth], store.contacts_by_recency(limit: 1).map { it.contact.id }
      assert_equal %w[aiden], store.contacts_by_recency(["aiden"]).map { it.contact.id }
    end
  end

  def test_contacts_by_recency_carries_the_stamp
    with_store({"aiden" => AIDEN}) do |store|
      recent = store.contacts_by_recency.fetch(0)

      assert_match TIMESTAMP, recent.updated_at
      assert_equal card_row(store, "aiden").fetch(:updated_at), recent.updated_at
    end
  end

  def test_a_change_is_stamped_when_it_is_logged
    with_store({"aiden" => AIDEN}) do |store|
      assert_match TIMESTAMP, store.changes.last.created_at
    end
  end

  ## The change log

  def test_a_put_records_the_card_and_its_etag
    with_store({"aiden" => AIDEN}) do |store|
      change = store.changes.last

      assert_equal "aiden", change.card_id
      assert_equal "put", change.action
      assert_equal ProTacts::Contact.etag_for(AIDEN), change.etag
    end
  end

  def test_every_write_is_logged_in_order
    with_store({"aiden" => AIDEN}) do |store|
      store.put("aiden", vcard(AIDEN.sub("Aiden", "Aiden Smith")))
      store.put("znorth", vcard(ZED))
      store.delete("aiden")

      assert_equal [%w[aiden put], %w[aiden put], %w[znorth put], %w[aiden delete]],
        store.changes.map { [it.card_id, it.action] }
      assert_equal store.changes.map { it.sequence }.sort, store.changes.map { it.sequence }
    end
  end

  ## The editor's write

  # save_edit is the store's own editor's path: the bytes land byte for
  # byte, the change-log entry carries the composed etag a client
  # would download, and the action names the side that wrote it — put
  # is a client's submission, edit is the admin's save. The birthday
  # passed beside the card is the model's whole new state
  # (docs/plans/2026-09-07-web-birthday-editor.md), so the caller
  # handing back the current one is the card-only save.
  def test_an_edit_stores_the_card_and_logs_the_composed_etag
    with_store({"aiden" => AIDEN_BORN}) do |store|
      edited = AIDEN.sub("FN:Aiden", "FN:Aiden Smith")

      contact = store.save_edit("aiden", vcard(edited),
                                birthday: ProTacts::Birthday.new(year: 1985, month: 4, day: 12), addresses: [], note: nil)

      assert_equal edited, card_row(store, "aiden").fetch(:vcard)
      composed = edited.sub("END:VCARD\r\n", "BDAY:1985-04-12\r\nEND:VCARD\r\n")
      assert_equal composed, contact.vcard.to_s
      assert_equal ProTacts::Contact.etag_for(composed), contact.etag
      change = store.changes.last
      assert_equal %w[aiden edit], [change.card_id, change.action]
      assert_equal ProTacts::Contact.etag_for(composed), change.etag
    end
  end

  # The hazard save_edit exists for: an editor's save carries no BDAY
  # line by construction, and put reads exactly that as a birthday the
  # client dropped — so running the save through put would delete the
  # model row and the contact's birthday with it. save_edit writes the
  # birthday it is handed, so the caller passing the current model —
  # what a card-only save does — keeps the row.
  def test_an_edit_writing_the_current_birthday_keeps_it
    with_store({"aiden" => AIDEN_BORN}) do |store|
      store.save_edit("aiden", vcard(AIDEN.sub("FN:Aiden", "FN:Aiden Smith")),
                      birthday: ProTacts::Birthday.new(year: 1985, month: 4, day: 12), addresses: [], note: nil)

      assert_equal ProTacts::Birthday.new(year: 1985, month: 4, day: 12), birthday_row(store, "aiden")
      assert_includes store.contact("aiden").vcard.to_s, "BDAY:1985-04-12"
    end
  end

  # A birthday edit is a model write, and the served card moves with
  # it: the composed BDAY lands at the new value, the stored bytes do
  # not move at all, and the change-log entry carries the new composed
  # etag — a client's token has to see what a device would download.
  def test_an_edit_with_a_new_birthday_moves_the_served_card_only
    with_store({"aiden" => AIDEN_BORN}) do |store|
      stored = AIDEN_BORN.sub("BDAY:1985-04-12\r\n", "")

      contact = store.save_edit("aiden", vcard(stored),
                                birthday: ProTacts::Birthday.new(month: 4, day: 12), addresses: [], note: nil)

      assert_equal stored, card_row(store, "aiden").fetch(:vcard)
      assert_includes contact.vcard.to_s, "BDAY;X-APPLE-OMIT-YEAR=1604:1604-04-12\r\n"
      assert_equal ProTacts::Birthday.new(month: 4, day: 12), birthday_row(store, "aiden")
      assert_equal contact.etag, store.changes.last.etag
    end
  end

  # Nil is the row's blank-equals-absent: the model row goes, and the
  # composed card with it.
  def test_an_edit_with_no_birthday_deletes_the_row
    with_store({"aiden" => AIDEN_BORN}) do |store|
      stored = AIDEN_BORN.sub("BDAY:1985-04-12\r\n", "")

      contact = store.save_edit("aiden", vcard(stored), birthday: nil, addresses: [], note: nil)

      assert_nil birthday_row(store, "aiden")
      refute_includes contact.vcard.to_s, "BDAY"
    end
  end

  def test_a_delete_leaves_a_tombstone_behind
    with_store({"aiden" => AIDEN}) do |store|
      assert store.delete("aiden")
      assert_nil store.contact("aiden")

      tombstone = store.changes.last
      assert_equal %w[aiden delete], [tombstone.card_id, tombstone.action]
      assert_nil tombstone.etag
    end
  end

  # The card is a component of its entity: a put makes one for a new
  # card, and a delete takes the entity and lets the cascade take
  # the card and everything keyed by it.
  def test_a_card_lives_and_dies_with_its_entity
    with_store({"aiden" => "BEGIN:VCARD\r\nVERSION:3.0\r\nFN:Aiden\r\nUID:aiden\r\nBDAY:1985-04-12\r\nEND:VCARD\r\n"}) do |store|
      group = store.create_group(name: "Booles")
      store.add_member(group, "aiden")
      entity = card_row(store, "aiden").fetch(:entity_id)
      assert_equal [entity], database(store)[:entities].where(id: entity).select_map(:id)

      store.delete("aiden")

      assert_empty database(store)[:entities].where(id: entity).all
      %i[cards birthdays group_members card_properties search_keys sort_keys].each do |table|
        assert_empty database(store)[table].all, table
      end
    end
  end

  def test_deleting_nothing_logs_nothing
    with_store({"aiden" => AIDEN}) do |store|
      before = store.changes.length

      refute store.delete("nobody")
      assert_equal before, store.changes.length
    end
  end

  def test_changes_can_be_read_from_a_sequence_on
    with_store({"aiden" => AIDEN}) do |store|
      token = store.changes.last.sequence
      store.put("znorth", vcard(ZED))

      assert_equal %w[znorth], store.changes(after: token).map { it.card_id }
    end
  end

  def test_one_cards_changes_come_back_newest_first
    with_store({"aiden" => AIDEN}) do |store|
      store.put("znorth", vcard(ZED))
      store.delete("aiden")

      log = store.changes_of("aiden")
      assert_equal %w[delete put], log.map { it.action }
      assert_operator log.first.sequence, :>, log.last.sequence
    end
  end

  # The tombstone outlives the card, which is the point of a card id
  # rather than a foreign key — and the history stays readable for an
  # id the cards table no longer has a row for.
  def test_a_deleted_cards_changes_still_read
    with_store({"aiden" => AIDEN}) do |store|
      store.delete("aiden")

      assert_equal %w[delete put], store.changes_of("aiden").map { it.action }
    end
  end

  ## Re-id

  def test_a_reid_moves_the_contact_onto_a_minted_id
    with_store({UUID => UUID_CARD}) do |store|
      entity = card_row(store, UUID).fetch(:entity_id)
      new_id = store.reid(UUID)

      assert ProTacts::ChangeId.minted?(new_id)
      assert_nil store.contact(UUID)
      assert_equal entity, card_row(store, new_id).fetch(:entity_id)
      assert_equal "BEGIN:VCARD\r\nVERSION:3.0\r\nFN:Aiden\r\nUID:#{new_id}\r\nEND:VCARD\r\n",
                   store.contact(new_id).vcard.to_s
    end
  end

  def test_a_reid_moves_the_birthday_the_memberships_and_the_index
    with_store({UUID => "BEGIN:VCARD\r\nVERSION:3.0\r\nFN:Aiden\r\nUID:#{UUID}\r\nBDAY:1985-04-12\r\nEND:VCARD\r\n"}) do |store|
      group = store.create_group(name: "Booles")
      store.add_member(group, UUID)

      new_id = store.reid(UUID)

      assert_equal ProTacts::Birthday.new(year: 1985, month: 4, day: 12), store.contact(new_id).birthday
      assert_equal [new_id], store.group(group).members
      assert_equal new_id, store.card_id_with_uid(new_id)
      assert database(store)[:card_properties].where(card_id: UUID).empty?
      assert_equal [new_id], store.search_keys_by_recency.keys
    end
  end

  def test_a_reid_tells_the_log_what_a_syncing_client_must_hear
    with_store({UUID => UUID_CARD}) do |store|
      new_id = store.reid(UUID)

      # The original put now names the new id, and the delete beside
      # the new put is the pair that moves a client off the old href.
      assert_equal [[new_id, "put"], [UUID, "delete"], [new_id, "put"]],
                   store.changes.map { [it.card_id, it.action] }
      # An old token's delta: both hrefs, the old one to hear it is gone.
      assert_equal [new_id, UUID], store.changes(after: 0).map { it.card_id }.uniq

      assert_equal store.contact(new_id).etag, store.changes.last.etag
      delete = store.changes.fetch(1)
      assert_equal UUID_CARD.lines.map(&:chomp), delete.diff.removed
      assert_equal %w[put put], store.changes_of(new_id).map { it.action }
    end
  end

  def test_a_reid_gives_a_card_with_no_uid_line_one
    with_store({"aiden" => "BEGIN:VCARD\r\nVERSION:3.0\r\nFN:Aiden\r\nEND:VCARD\r\n"}) do |store|
      new_id = store.reid("aiden")

      assert_equal "UID:#{new_id}", store.contact(new_id).vcard.to_s.lines.fetch(-2).chomp
    end
  end

  def test_reiding_an_unknown_contact_raises
    with_store({}) do |store|
      assert_raises(Sequel::NoMatchingRow) { store.reid("nope") }
    end
  end

  def test_a_first_write_adds_the_whole_card
    with_store({"aiden" => AIDEN}) do |store|
      diff = store.changes.last.diff

      assert_equal AIDEN.lines.map(&:chomp), diff.added
      assert_empty diff.removed
    end
  end

  def test_a_writes_diff_records_the_lines_it_moved
    with_store({"aiden" => AIDEN}) do |store|
      store.put("aiden", vcard(AIDEN.sub("FN:Aiden", "FN:Aiden Smith")))

      diff = store.changes.last.diff
      assert_equal ["FN:Aiden Smith"], diff.added
      assert_equal ["FN:Aiden"], diff.removed
    end
  end

  # The tombstone is the only record left of a deleted card, the row
  # being gone: what it carries away is the whole of what was there.
  def test_a_tombstone_carries_the_card_away
    with_store({"aiden" => AIDEN}) do |store|
      store.delete("aiden")

      diff = store.changes.last.diff
      assert_equal AIDEN.lines.map(&:chomp), diff.removed
      assert_empty diff.added
    end
  end

  # The diff describes the card a client downloads, the same one the
  # logged etag hashes — so a birthday that moved to the model, and is
  # composed back in on every read, is a line the diff records adding
  # even though no stored card carries it.
  def test_the_diff_is_of_the_card_as_served
    with_store({"aiden" => AIDEN}) do |store|
      store.put("aiden", vcard(AIDEN_BORN))

      assert_equal ["BDAY:1985-04-12"], store.changes.last.diff.added
    end
  end

  # A group's line is in the served card either side of a member's
  # write, so it cancels: what a member's entry records is what the
  # member's write did, not what it inherited while doing it.
  def test_a_lent_line_is_no_part_of_a_members_diff
    with_store({"aiden" => AIDEN}) do |store|
      FixtureData.seed_group(store, members: ["aiden"], lines: [HOUSEHOLD_ADDRESS])
      served = store.contact("aiden").vcard.to_s

      store.put("aiden", vcard(served.sub("FN:Aiden", "FN:Aiden Smith")))

      diff = store.changes.last.diff
      assert_equal ["FN:Aiden Smith"], diff.added
      assert_equal ["FN:Aiden"], diff.removed
    end
  end

  def test_an_unknown_cards_changes_are_empty
    with_store({"aiden" => AIDEN}) do |store|
      assert_empty store.changes_of("nobody")
    end
  end

  # A sequence number is never reused, so a client holding an old token
  # cannot be handed changes numbered below ones it has already seen.
  def test_sequence_numbers_are_not_reused_after_a_delete
    with_store({"aiden" => AIDEN}) do |store|
      highest = store.changes.last.sequence
      store.delete("aiden")
      store.put("znorth", vcard(ZED))

      assert_operator store.changes.last.sequence, :>, highest
    end
  end

  # The whole reason the cards and the log are one database. Both tests
  # below fail part way through a write that has already put the card
  # row in: if the transaction were dropped, the card would survive and a
  # client's sync token would point at a history that never happened.
  #
  # Refusing a bad id does not test this, however it is named:
  # Contact's constructor raises before the transaction opens, so
  # nothing was ever attempted.
  def test_a_write_that_fails_at_the_log_leaves_no_card
    Dir.mktmpdir do |dir|
      path = Pathname.new(dir) / "contacts.db"

      FailingLog.connect(path) do |store|
        assert_raises(RuntimeError) { store.put("aiden", vcard(AIDEN)) }
      end

      # Reopened, so this is the file talking and not a cache.
      ProTacts::Store.connect(path) do |store|
        assert_empty store.contacts
        assert_empty store.changes
      end
    end
  end

  # A put joins a transaction already open — the group fan-out this
  # design needs — so a rollback out there has to take the card, its log
  # entry and its index rows with it.
  def test_a_put_inside_a_failed_transaction_is_rolled_back_whole
    with_store do |store|
      assert_raises(RuntimeError) do
        database(store).transaction do
          store.put("aiden", vcard(AIDEN))
          raise "the fan-out failed"
        end
      end

      assert_empty store.contacts
      assert_empty store.changes
      assert_empty indexed_names(store, "aiden")
    end
  end

  ## The index

  def test_a_card_is_indexed_by_property
    with_store({"aiden" => AIDEN}) do |store|
      assert_equal %w[BEGIN VERSION FN UID END], indexed_names(store, "aiden")
    end
  end

  def test_parameters_are_indexed_with_their_property
    with_store({"aiden" => AIDEN.sub("FN:Aiden", "TEL;TYPE=work,voice:+1-555-1234\r\nFN:Aiden")}) do |store|
      assert_equal [%w[TYPE work], %w[TYPE voice]], indexed_parameters(store, "aiden", "TEL")
    end
  end

  # A card's own values, folded, and nothing its groups lend: a lent
  # address is matched as the group's (Admin::Search::Key).
  def test_a_card_is_keyed_for_the_search_off_its_own_lines
    card = AIDEN.sub("FN:Aiden\r\n", "FN:Áiden\r\nNICKNAME:Ade\r\nTEL:+1 (555) 123-4567\r\nNOTE:Plays chess\r\n")
    with_store({"aiden" => card}) do |store|
      group = store.create_group(name: "Booles")
      store.add_member(group, "aiden")
      store.set_group_components(group, [HOUSEHOLD], nil)

      key = store.search_keys_by_recency.fetch("aiden")
      assert_equal ["aiden", "ade", "plays chess"], key.texts
      assert_equal ["15551234567"], key.phones
      assert_equal ["aiden", "ade"], key.names
    end
  end

  def test_keys_are_listed_newest_first
    with_store({"aiden" => AIDEN}) do |store|
      sleep 0.002
      store.put("znorth", vcard(ZED))

      assert_equal %w[znorth aiden], store.search_keys_by_recency.keys
    end
  end

  def test_replacing_a_card_replaces_its_index_rows
    with_store({"aiden" => AIDEN}) do |store|
      store.put("aiden", vcard(AIDEN.sub("FN:Aiden\r\n", "")))

      assert_equal %w[BEGIN VERSION UID END], indexed_names(store, "aiden")
    end
  end

  def test_deleting_a_card_takes_its_index_rows_with_it
    with_store({"aiden" => AIDEN}) do |store|
      store.delete("aiden")

      assert_empty indexed_names(store, "aiden")
      assert_empty indexed_parameters(store, "aiden", "FN")
    end
  end

  # The index is derived and nothing else is authoritative in it, so
  # throwing it away and deriving it again from the cards alone has to
  # land in exactly the same place.
  def test_the_index_can_be_rebuilt_from_the_cards_alone
    with_store({"aiden" => AIDEN, "znorth" => ZED}) do |store|
      before = index_rows(store)
      refute_empty before

      wreck_the_index(store)
      refute_equal before, index_rows(store)

      store.rebuild_index

      assert_equal before, index_rows(store)
    end
  end

  # Rows, not contacts, so that a rebuild which stamped updated_at would
  # be caught: the index is derived, and deriving it again is not a write
  # to the card it came from.
  def test_rebuilding_the_index_leaves_the_cards_and_the_log_alone
    with_store({"aiden" => AIDEN, "znorth" => ZED}) do |store|
      cards = database(store)[:cards].order(:id).all
      changes = store.changes

      sleep 0.002
      store.rebuild_index

      assert_equal cards, database(store)[:cards].order(:id).all
      assert_equal changes, store.changes
    end
  end

  ## Cards that will not parse

  # Fail open: the bytes are what gets served, so a card the parser
  # cannot read is still a contact. Its unreadable lines contribute
  # nothing to the index and cost the index nothing else.
  def test_an_unparseable_card_is_still_stored_and_served
    with_store({"broken" => "this is not a vCard\r\n"}) do |store|
      assert_equal "this is not a vCard\r\n", store.contact("broken").vcard.to_s
      assert_empty indexed_names(store, "broken")
    end
  end

  # The collection's half of fail open: a card the parser cannot read
  # costs the listing nothing, every other contact serves beside it,
  # and the ctag moves on its arrival — the broken card is served from
  # its bytes like any other, so the tag counts it.
  def test_every_other_contact_serves_beside_one_unparseable_card
    with_store({"aiden" => AIDEN, "znorth" => ZED}) do |store|
      good_cards = store.ctag
      store.put("broken", vcard("this is not a vCard\r\n"))

      assert_equal %w[aiden broken znorth], store.contacts.map { it.id }
      assert_equal AIDEN, store.contact("aiden").vcard.to_s
      assert_equal ZED, store.contact("znorth").vcard.to_s
      refute_equal good_cards, store.ctag
    end
  end

  # The index is what this server understood, not an all-or-nothing
  # verdict on the card.
  def test_a_card_is_indexed_by_the_lines_that_read
    unreadable = AIDEN.sub("FN:Aiden\r\n", "FN:Aiden\r\nTEL;HOME:+1-555-1234\r\n")
    with_store({"aiden" => unreadable}) do |store|
      assert_equal %w[BEGIN VERSION FN UID END], indexed_names(store, "aiden")
      assert_equal unreadable, store.contact("aiden").vcard.to_s
    end
  end

  ## Birthdays

  AIDEN_BORN = AIDEN.sub("FN:Aiden\r\n", "FN:Aiden\r\nBDAY:1985-04-12\r\n")

  # The stored card carries no BDAY — a partial date has no vCard 3.0
  # spelling — and every read composes the birthday back in, so the
  # served card is the submitted one with the line back where compose
  # puts it.
  def test_a_birthday_is_stored_beside_the_card_and_served_within_it
    with_store({"aiden" => AIDEN_BORN}) do |store|
      assert_equal AIDEN, card_row(store, "aiden").fetch(:vcard)
      assert_equal AIDEN.sub("END:VCARD\r\n", "BDAY:1985-04-12\r\nEND:VCARD\r\n"), store.contact("aiden").vcard.to_s
    end
  end

  # The composed card is what an etag describes, on a read and in the
  # change log alike, so a client's If-Match and its sync token both
  # talk about the card it downloads.
  def test_the_etag_and_the_log_describe_the_composed_card
    with_store({"aiden" => AIDEN_BORN}) do |store|
      composed = AIDEN.sub("END:VCARD\r\n", "BDAY:1985-04-12\r\nEND:VCARD\r\n")

      assert_equal ProTacts::Contact.etag_for(composed), store.contact("aiden").etag
      assert_equal ProTacts::Contact.etag_for(composed), store.changes.last.etag
    end
  end

  # The ctag follows the composed card too: a birthday moved is a
  # change a client must see, even when the stored bytes did not move.
  def test_the_ctag_moves_with_a_birthday_alone
    with_store({"aiden" => AIDEN}) do |store|
      before = store.ctag
      store.put("aiden", vcard(AIDEN.sub("END:VCARD\r\n", "BDAY:1985-04-12\r\nEND:VCARD\r\n")))

      refute_equal before, store.ctag
    end
  end

  # iOS writes every birthday with VALUE=date spelled out
  # (docs/apple-contacts.md), and the line moves into the model like a
  # bare one, served back in the model's spelling.
  def test_a_birthday_spelling_out_value_date_moves_into_the_model
    with_store({"aiden" => AIDEN}) do |store|
      store.put("aiden", vcard(AIDEN.sub("END:VCARD\r\n", "BDAY;value=date:1985-04-12\r\nEND:VCARD\r\n")))

      assert_equal ProTacts::Birthday.new(year: 1985, month: 4, day: 12), birthday_row(store, "aiden")
      assert_equal AIDEN, card_row(store, "aiden").fetch(:vcard)
      assert_equal AIDEN.sub("END:VCARD\r\n", "BDAY:1985-04-12\r\nEND:VCARD\r\n"), store.contact("aiden").vcard.to_s
    end
  end

  def test_an_apple_no_year_birthday_round_trips
    with_store({"aiden" => AIDEN.sub("END:VCARD\r\n", "BDAY;X-APPLE-OMIT-YEAR=1604:1604-04-12\r\nEND:VCARD\r\n")}) do |store|
      assert_equal ProTacts::Birthday.new(month: 4, day: 12), birthday_row(store, "aiden")
    end
  end

  # A submitted card with no BDAY deletes the birthday — the client
  # was served one and sent its card back without it, which on a
  # read-modify-write client is the user removing it.
  def test_a_card_put_back_without_its_served_birthday_loses_it
    with_store({"aiden" => AIDEN_BORN}) do |store|
      store.put("aiden", vcard(AIDEN))

      assert_nil birthday_row(store, "aiden")
      assert_equal AIDEN, store.contact("aiden").vcard.to_s
    end
  end

  # A birthday no client can see — year alone, month alone, day alone,
  # year and month — survives a round trip the client never saw a
  # birthday in.
  def test_a_birthday_no_client_can_see_survives_a_card_without_one
    with_store({"aiden" => AIDEN}) do |store|
      database(store)[:birthdays].insert(card_id: "aiden", year: 1985)

      store.put("aiden", vcard(AIDEN.sub("FN:Aiden", "FN:Aiden Smith")))

      assert_equal ProTacts::Birthday.new(year: 1985), birthday_row(store, "aiden")
      assert_equal AIDEN.sub("FN:Aiden", "FN:Aiden Smith"), store.contact("aiden").vcard.to_s
    end
  end

  # The card's own line speaks for itself, and nothing composes a
  # second one beside it. A fold travels with its line, byte for byte.
  def test_an_unmodeled_bday_stays_in_the_card_and_empties_the_model
    ["BDAY:1985-13", "BDAY:1985-\r\n 13\r\n", "BDAY:1985-04-12\r\nBDAY:1986-04-12\r\n"].each do |bday|
      unmodeled = AIDEN.sub("END:VCARD\r\n", "#{bday}END:VCARD\r\n")

      with_store({"aiden" => AIDEN_BORN}) do |store|
        store.put("aiden", vcard(unmodeled))

        assert_equal unmodeled, store.contact("aiden").vcard.to_s, bday
        assert_nil birthday_row(store, "aiden"), bday
      end
    end
  end

  # A bare CR packs two content lines into one physical line, a shape
  # the parser is built to assume macOS never sends, so the line is
  # never read. The store says nothing about it: a value it never read
  # is not a value it failed to recognize, and reporting it as an odd
  # BDAY would send anyone reading the message looking in the wrong
  # place. WebTest holds the report worth making, at the arrival.
  def test_a_bday_sharing_its_line_arrives_whole_and_unreported
    shared = AIDEN.sub("END:VCARD\r\n", "BDAY:1985-04-12\rNOTE:b\r\nEND:VCARD\r\n")

    with_store({"aiden" => AIDEN_BORN}) do |store|
      store.put("aiden", vcard(shared))
      messages = sentry_messages

      assert_equal shared, store.contact("aiden").vcard.to_s
      assert_nil birthday_row(store, "aiden")
      assert_empty messages
    end
  end

  # The four shapes no client displays go into the model and are never
  # sent, so a card sent back without them has not deleted them.
  def test_a_birthday_no_client_is_sent_survives_a_rewrite
    {
      "BDAY:1985-04" => ProTacts::Birthday.new(year: 1985, month: 4),
      "BDAY:1985" => ProTacts::Birthday.new(year: 1985),
      "BDAY:--04" => ProTacts::Birthday.new(month: 4),
      "BDAY:---12" => ProTacts::Birthday.new(day: 12),
    }.each do |line, birthday|
      with_store({"aiden" => AIDEN.sub("END:VCARD\r\n", "#{line}\r\nEND:VCARD\r\n")}) do |store|
        assert_equal AIDEN, store.contact("aiden").vcard.to_s, line

        edited = AIDEN.sub("FN:Aiden", "FN:Aiden Smith")
        store.put("aiden", vcard(edited))

        assert_equal edited, store.contact("aiden").vcard.to_s, line
        assert_equal birthday, birthday_row(store, "aiden"), line
      end
    end
  end

  # A month and day goes out as the sentinel whatever spelling it came
  # in, including the extended one iOS misreads as a year-2 date and the
  # parameterless 1604 iOS writes back.
  def test_a_month_and_day_in_any_spelling_goes_out_as_the_sentinel
    ["BDAY:--11-27", "BDAY:--1127", "BDAY;value=date:1604-11-27"].each do |line|
      with_store({"aiden" => AIDEN.sub("END:VCARD\r\n", "#{line}\r\nEND:VCARD\r\n")}) do |store|
        assert_equal ProTacts::Birthday.new(month: 11, day: 27), birthday_row(store, "aiden"), line
        assert_equal AIDEN.sub("END:VCARD\r\n", "BDAY;X-APPLE-OMIT-YEAR=1604:1604-11-27\r\nEND:VCARD\r\n"),
          store.contact("aiden").vcard.to_s, line
      end
    end
  end

  # --0412 goes out as the sentinel, so a rewrite without it removed a
  # birthday the client was sent, and the deletion is honored.
  def test_a_birthday_a_client_renders_is_deleted_by_a_rewrite_without_it
    with_store({"aiden" => AIDEN.sub("END:VCARD\r\n", "BDAY:--0412\r\nEND:VCARD\r\n")}) do |store|
      store.put("aiden", vcard(AIDEN))

      assert_equal AIDEN, store.contact("aiden").vcard.to_s
      assert_nil birthday_row(store, "aiden")
    end
  end

  # A shared line never reaches the model, so it stays in the stored
  # card, and a rewrite dropping it is reported rather than silent.
  def test_a_rewrite_dropping_a_shared_bday_line_is_reported
    shared = AIDEN.sub("END:VCARD\r\n", "BDAY:1985-04\rNOTE:b\r\nEND:VCARD\r\n")
    edited = AIDEN.sub("FN:Aiden", "FN:Aiden Smith")

    with_store({"aiden" => shared}) do |store|
      store.put("aiden", vcard(edited))
      messages = sentry_messages

      assert_equal edited, store.contact("aiden").vcard.to_s
      assert_equal 1, messages.length
    end
  end

  # A submission carrying any BDAY replaces what was there, a birthday
  # no client was sent included: PUT is a whole-card replace.
  def test_a_submitted_birthday_replaces_one_no_client_was_sent
    with_store({"aiden" => AIDEN.sub("END:VCARD\r\n", "BDAY:1985-04\r\nEND:VCARD\r\n")}) do |store|
      born = AIDEN.sub("END:VCARD\r\n", "BDAY:1985-04-12\r\nEND:VCARD\r\n")

      store.put("aiden", vcard(born))

      assert_equal ProTacts::Birthday.new(year: 1985, month: 4, day: 12), birthday_row(store, "aiden")
      assert_equal born, store.contact("aiden").vcard.to_s
    end
  end

  # The loss report, the rewrite's half of the arrival one: a stored
  # BDAY the model did not take is about to be dropped, and nobody
  # would know.
  def test_a_rewrite_dropping_an_unrecognized_bday_is_reported
    with_store({"aiden" => AIDEN.sub("END:VCARD\r\n", "BDAY:1985-13\r\nEND:VCARD\r\n")}) do |store|
      # The seed's own arrival report is not this test's subject.
      clear_sentry_events
      store.put("aiden", vcard(AIDEN.sub("FN:Aiden", "FN:Aiden Smith")))
      messages = sentry_messages

      assert_equal 1, messages.length
      assert_match(/BDAY/, messages.fetch(0))
    end
  end

  # A rewrite over birthdays the model holds has no line to drop.
  def test_a_rewrite_over_known_bdays_stays_quiet
    ["BDAY:--0412", "BDAY:1985-04"].each do |line|
      with_store({"aiden" => AIDEN.sub("END:VCARD\r\n", "#{line}\r\nEND:VCARD\r\n")}) do |store|
        store.put("aiden", vcard(AIDEN.sub("FN:Aiden", "FN:Aiden Smith")))

        assert_empty sentry_messages, line
      end
    end
  end

  # Both ways a BDAY misses the reader, and the one that is neither: a
  # component out of range (month 13, day 32), a spelling its grammar
  # does not take (undashed, unpadded — see Birthday's patterns), and a
  # BDAY the card hangs off a property group. Why it reports rather
  # than stores quietly is EditedContact#report_unrecognized_bday_line.
  def test_an_unrecognized_bday_arriving_is_reported
    ["BDAY:1985-13", "BDAY:--0432", "BDAY:19850412", "BDAY:1985-4", "item1.BDAY:1985-04-12"].each do |line|
      with_store({}) do |store|
        clear_sentry_events
        store.put("aiden", vcard(AIDEN.sub("END:VCARD\r\n", "#{line}\r\nEND:VCARD\r\n")))

        assert_equal 1, sentry_messages.length, line
      end
    end
  end

  def test_a_bday_the_server_knows_arrives_quietly
    ["BDAY:1985-04-12", "BDAY:1985-04-12T23:10:00Z", "BDAY;X-APPLE-OMIT-YEAR=1604:1604-04-12",
      "BDAY:--0412", "BDAY:--04-12", "BDAY:1985-04", "BDAY:1985", "BDAY:--04", "BDAY:---12",
      "BDAY;value=date:1985-04-12"].each do |line|
      with_store({}) do |store|
        store.put("aiden", vcard(AIDEN.sub("END:VCARD\r\n", "#{line}\r\nEND:VCARD\r\n")))

        assert_empty sentry_messages, line
      end
    end
  end

  # A contact has one birthday, so several BDAY lines are reported even
  # when each would read on its own.
  def test_several_bday_lines_are_reported_whatever_they_hold
    with_store({}) do |store|
      store.put("aiden", vcard(AIDEN.sub("END:VCARD\r\n", "BDAY:1985-04-12\r\nBDAY:1986-04-12\r\nEND:VCARD\r\n")))
      messages = sentry_messages

      assert_equal 1, messages.length
      assert_match "2 BDAY lines", messages.fetch(0)
    end
  end

  ## The change log
  def test_a_stored_card_is_never_indexed_with_a_bday
    with_store({"aiden" => AIDEN_BORN}) do |store|
      assert_equal %w[BEGIN VERSION FN UID END], indexed_names(store, "aiden")
    end
  end

  def test_deleting_a_card_takes_its_birthday_with_it
    with_store({"aiden" => AIDEN_BORN}) do |store|
      store.delete("aiden")

      assert_empty database(store)[:birthdays].all
    end
  end

  ## Upcoming birthdays

  NO_YEAR = "BEGIN:VCARD\r\nVERSION:3.0\r\nFN:No Year\r\n" \
    "BDAY;X-APPLE-OMIT-YEAR=1604:1604-06-15\r\nUID:noyear\r\nEND:VCARD\r\n"

  # Arrival order is the coming year's, not the calendar's: a
  # birthday already passed this year wraps onto next year and sorts
  # after one still ahead, and one already here today is first.
  def test_upcoming_birthdays_arrive_in_order_across_the_year_wrap
    september = Date.new(2026, 9, 3)
    ahead = AIDEN.sub("FN:Aiden\r\n", "FN:Aiden\r\nBDAY:1985-09-04\r\n")
    passed = ZED.sub("FN:Zed\r\n", "FN:Zed\r\nBDAY:1990-03-15\r\n")
    today = "BEGIN:VCARD\r\nVERSION:3.0\r\nFN:Today\r\nBDAY:2000-09-03\r\nUID:today\r\nEND:VCARD\r\n"

    with_store({"aiden" => ahead, "znorth" => passed, "today" => today}) do |store|
      upcoming = store.upcoming_birthdays(10, today: september)

      assert_equal %w[today aiden znorth], upcoming.map { it.contact.id }
      assert_equal Date.new(2026, 9, 3), upcoming.fetch(0).occurs_on
      assert_equal Date.new(2026, 9, 4), upcoming.fetch(1).occurs_on
      assert_equal Date.new(2027, 3, 15), upcoming.fetch(2).occurs_on
    end
  end

  def test_upcoming_birthdays_take_the_first_n
    september = Date.new(2026, 9, 3)
    cards = (1..3).to_h { |n|
      ["c#{n}", "BEGIN:VCARD\r\nVERSION:3.0\r\nFN:Contact #{n}\r\nBDAY:1990-09-0#{n + 4}\r\nUID:c#{n}\r\nEND:VCARD\r\n"]
    }

    with_store(cards) do |store|
      assert_equal %w[c1 c2], store.upcoming_birthdays(2, today: september).map { it.contact.id }
    end
  end

  # The age is the view's question, not the query's.
  def test_a_birthday_without_a_year_is_upcoming
    september = Date.new(2026, 9, 3)

    with_store({"noyear" => NO_YEAR}) do |store|
      upcoming = store.upcoming_birthdays(10, today: september)

      assert_equal 1, upcoming.length
      assert_equal "noyear", upcoming.fetch(0).contact.id
      assert_equal Date.new(2027, 6, 15), upcoming.fetch(0).occurs_on
    end
  end

  def test_birthdays_on_no_calendar_day_are_left_out
    september = Date.new(2026, 9, 3)

    with_store({"aiden" => AIDEN_BORN, "noyear" => NO_YEAR, "znorth" => ZED}) do |store|
      database(store)[:birthdays].where(card_id: "noyear").update(year: 1990, month: 6, day: nil)
      database(store)[:birthdays].insert(card_id: "znorth", year: 1990)

      assert_equal %w[aiden], store.upcoming_birthdays(10, today: september).map { it.contact.id }
    end
  end

  # The transaction the whole design turns on, birthdays included: a
  # birthday must not survive a write whose log entry failed.
  def test_a_failed_birthday_write_leaves_no_birthday
    Dir.mktmpdir do |dir|
      path = Pathname.new(dir) / "contacts.db"

      FailingLog.connect(path) do |store|
        assert_raises(RuntimeError) { store.put("aiden", vcard(AIDEN_BORN)) }
      end

      ProTacts::Store.connect(path) do |store|
        assert_empty store.contacts
        assert_empty database(store)[:birthdays].all
      end
    end
  end

  ## Groups

  HOUSEHOLD_ADDRESS = "ADR;TYPE=home:;;7 Calculus Close;London;England;NW1 1AB;United Kingdom" #: String
  # The same address as the group's component: seven components and
  # the label the line's TYPE carries, what a write stores and the
  # composed card renders back in the store's own spelling.
  HOUSEHOLD = ProTacts::Contact::Address.new(
    po_box: "", extended: "", street: "7 Calculus Close", locality: "London", region: "England",
    postal_code: "NW1 1AB", country: "United Kingdom", label: "home"
  ) #: ProTacts::Contact::Address
  RENDERED_ADDRESS = "ADR;TYPE=HOME:;;7 Calculus Close;London;England;NW1 1AB;United Kingdom" #: String
  HOUSEHOLD_NOTE = "NOTE:Gate code 1854." #: String
  NOTE_TEXT = "Gate code 1854." #: String

  # What a group lends now, in the order it lends it — the components
  # a propagated edit rewrites, as the lines a save renders them in.
  def lent_lines(store, group)
    store.group(group).composed_lines
  end

  # A member's served card is the stored one with the group's lines
  # composed in, and the birthday composed after them — every read,
  # single or listed, hands out the same composed card. A lent note
  # composes as a section of the one NOTE, headed by the group's
  # label — its id, this group being nameless
  # (docs/plans/2026-09-25-one-note-per-contact.md).
  def test_a_member_serves_the_group_lines_composed_in
    born = AIDEN.sub("FN:Aiden\r\n", "FN:Aiden\r\nBDAY:1985-12-10\r\n")

    with_store({"aiden" => born, "znorth" => ZED}) do |store|
      id = FixtureData.seed_group(store, members: ["aiden"], lines: [HOUSEHOLD_ADDRESS, HOUSEHOLD_NOTE])
      marker = store.contact("aiden").lent.fetch(0).marker_line
      composed = AIDEN.sub(
        "END:VCARD\r\n",
        "#{RENDERED_ADDRESS}\r\nNOTE:Shared · #{id}:\\nGate code 1854.\r\nBDAY:1985-12-10\r\n" \
        "#{marker}\r\nEND:VCARD\r\n",
      )

      assert_equal composed, store.contact("aiden").vcard.to_s
      assert_equal composed, store.contacts.find { it.id == "aiden" }.vcard.to_s
      listed = store.contacts_by_recency.find { it.contact.id == "aiden" }.contact
      assert_equal store.contact("aiden").served_addresses.map(&:street), listed.served_addresses.map(&:street)
      assert_equal store.contact("aiden").lent.map { |row| [row.group.label, row.note] },
                   listed.lent.map { |row| [row.group.label, row.note] }
    end
  end

  # A listed contact is the index's reading of the card, and reads the
  # same as the contact itself does: names, a labelled phone, quoted
  # and repeated parameters, an email, the birthday, and whether there
  # is a picture, without the picture's payload.
  def test_a_listed_contact_reads_as_the_contact_does
    card = PhotoCard.photo("aiden", bytes: 64).sub(
      "END:VCARD\r\n",
      "N:North;Aiden;;;\r\nNICKNAME:Ade\r\nORG:Calculus\\, Ltd\r\n" \
      "item1.TEL;TYPE=CELL;TYPE=pref:+44 20 7946 0000\r\nitem1.X-ABLabel:_$!<Mobile>!$_\r\n" \
      "EMAIL;TYPE=\"work,internet\":a@example.com\r\nBDAY:1985-12-10\r\nEND:VCARD\r\n",
    )

    with_store({"aiden" => card, "znorth" => ZED}) do |store|
      contact = store.contact("aiden")
      listed = store.listed_contacts(["aiden"]).fetch(0)

      %i[id name name_components nickname organization company? birthday photo?].each do |reading|
        assert_equal contact.public_send(reading), listed.public_send(reading), reading
      end
      assert_equal contact.phones.map { [it.value, it.label, it.types] }, listed.phones.map { [it.value, it.label, it.types] }
      assert_equal contact.emails.map { [it.value, it.types] }, listed.emails.map { [it.value, it.types] }
      assert_predicate listed, :photo?
      refute_predicate store.listed_contacts(["znorth"]).fetch(0), :photo?
      assert_equal %w[aiden znorth], store.listed_contacts.map(&:id)
    end
  end

  # A contact in no group serves the stored bytes with the etag it
  # always had — the byte-identity the whole fixture replay stands on.
  def test_a_contact_in_no_group_serves_unchanged_bytes_and_etag
    with_store({"aiden" => AIDEN, "znorth" => ZED}) do |store|
      before = store.contact("aiden")
      FixtureData.seed_group(store, members: ["znorth"], lines: [HOUSEHOLD_ADDRESS])

      after = store.contact("aiden")
      assert_equal AIDEN, after.vcard.to_s
      assert_equal before.etag, after.etag
    end
  end

  # Membership is the only lever: a contact that leaves the group
  # serves its own bytes again, at the etag it had before any of the
  # group's lines reached it.
  def test_leaving_a_group_restores_the_stored_bytes
    with_store({"aiden" => AIDEN}) do |store|
      before = store.contact("aiden").etag
      FixtureData.seed_group(store, members: ["aiden"], lines: [HOUSEHOLD_ADDRESS])
      refute_equal before, store.contact("aiden").etag

      database(store)[:group_members].where(card_id: "aiden").delete
      assert_equal AIDEN, store.contact("aiden").vcard.to_s
      assert_equal before, store.contact("aiden").etag
    end
  end

  # Two groups' sections compose in group-id order, then position —
  # the order is a fact of the schema, not of whichever join SQLite
  # returns first, so the composed bytes never move between reads. The
  # ids are minted rather than chosen, so the expectation is sorted by
  # them: which group leads is the ids' business, that the id decides
  # it rather than the creation order is this test's. Both groups are
  # nameless, so each section is headed by the id that ordered it.
  def test_two_groups_compose_in_a_fixed_order
    with_store({"aiden" => AIDEN}) do |store|
      lent = [HOUSEHOLD_NOTE, "NOTE:Second note."].to_h { |line|
        [FixtureData.seed_group(store, members: ["aiden"], lines: [line]), line]
      }

      first, second = lent.keys.sort
      text = -> gid { lent.fetch(gid).split(":", 2).fetch(1) }
      value = "Shared · #{first}:\n#{text.(first)}\n\nShared · #{second}:\n#{text.(second)}"
      markers = store.contact("aiden").lent.map(&:marker_line).join("\r\n")
      composed = AIDEN.sub(
        "END:VCARD\r\n",
        "NOTE:#{ProTacts::VCard.escape(value)}\r\n#{markers}\r\nEND:VCARD\r\n",
      )
      assert_equal composed, store.contact("aiden").vcard.to_s
    end
  end

  # The index projects the stored cards, and no stored card carries an
  # inherited line: the group's address is in the served card and in
  # no index row, and rebuilding the index leaves it that way.
  def test_the_index_holds_nothing_the_group_composes_in
    with_store({"aiden" => AIDEN}) do |store|
      FixtureData.seed_group(store, members: ["aiden"], lines: [HOUSEHOLD_ADDRESS])

      assert_includes store.contact("aiden").vcard.to_s, RENDERED_ADDRESS
      assert_includes indexed_names(store, "aiden"), "FN"
      refute_includes indexed_names(store, "aiden"), "ADR"

      store.rebuild_index
      refute_includes indexed_names(store, "aiden"), "ADR"
    end
  end

  # A PUT and an editor's save both hand back the composed contact —
  # the etag each records in the change log is the composed card's, so
  # a client's token describes what there is to download. The first
  # entry is with_store's own seed put, logged before the group existed.
  #
  # The PUT submits the served card, as a client does: a submission
  # missing the lent line is that member deleting it, which is a
  # different test's subject.
  def test_writes_log_the_composed_etag_for_a_member
    with_store({"aiden" => AIDEN}) do |store|
      FixtureData.seed_group(store, members: ["aiden"], lines: [HOUSEHOLD_ADDRESS])

      put = store.put("aiden", vcard(store.contact("aiden").vcard.to_s))
      edit = store.save_edit("aiden", vcard(AIDEN), birthday: nil, addresses: [], note: nil)
      logged = database(store)[:changes].where(card_id: "aiden").order(:sequence).all

      assert_equal [put.etag, edit.etag], logged.last(2).map { it[:etag] }
      assert_includes put.vcard.to_s, RENDERED_ADDRESS
    end
  end

  # The note-bearing member's round trip, the one the one-note shape
  # exists for: a client PUTs back the served card and the member's
  # own note is what is stored — the group's section gone, nothing
  # propagated, the composed etag standing — so a client that changed
  # nothing hears of nothing (docs/plans/2026-09-25-one-note-per-
  # contact.md).
  def test_a_note_bearing_members_served_card_round_trips
    stored = AIDEN.sub("END:VCARD\r\n", "NOTE:Own note.\r\nEND:VCARD\r\n")

    with_store({"aiden" => stored}) do |store|
      id = FixtureData.seed_group(store, name: "Booles", members: ["aiden"], lines: [HOUSEHOLD_NOTE])

      served = store.contact("aiden")
      put = store.put("aiden", vcard(served.vcard.to_s))
      change = store.changes_of("aiden").first

      assert_includes put.vcard.to_s, "NOTE:Own note.\\n\\nShared · Booles:\\nGate code 1854.\r\n"
      assert_equal AIDEN, put.stored.to_s
      assert_equal "Own note.", put.note
      assert_equal [HOUSEHOLD_NOTE], store.group(id).composed_lines
      assert_equal served.etag, change.etag
      assert_empty change.diff.added
      assert_empty change.diff.removed
    end
  end

  # Every served address carries the group lending it, whole, on the
  # single read and on the listing read that composes a whole
  # collection — a screen tags a row as the household's from either.
  def test_an_inherited_line_carries_its_group
    with_store({"aiden" => AIDEN}) do |store|
      id = FixtureData.seed_group(store, name: "Household", members: ["aiden"], lines: [HOUSEHOLD_ADDRESS])

      listed = store.contacts.find { it.id == "aiden" }
      [store.contact("aiden"), listed].each do |contact|
        assert_equal store.group(id), contact.served_addresses.fetch(0).lent_by
      end
    end
  end

  # Membership is a read of its own: every group a contact is in,
  # under the label a screen shows it by — the name, or the id where
  # there is no name — ordered by id so a rename never moves a tag. A
  # group that lends nothing is a membership like any other; it is the
  # inherited reads, not this one, that have nothing of it to carry.
  def test_the_groups_a_contact_is_in_are_read_with_their_labels
    with_store({"aiden" => AIDEN, "znorth" => ZED}) do |store|
      named = FixtureData.seed_group(store, name: "Booles", members: ["aiden"], lines: [HOUSEHOLD_ADDRESS])
      nameless = FixtureData.seed_group(store, members: ["aiden"], lines: [])
      FixtureData.seed_group(store, name: "Neighbours", members: [], lines: [HOUSEHOLD_NOTE])

      expected = {named => "Booles", nameless => nameless}.sort.map { it.last }
      assert_equal expected, store.groups_of("aiden").map(&:label)
      assert_empty store.groups_of("znorth")
    end
  end

  def test_a_group_read_with_its_members_lists_them_in_order
    with_store({"znorth" => ZED, "aiden" => AIDEN}) do |store|
      FixtureData.seed_group(store, name: "Booles", members: ["znorth", "aiden"])

      assert_equal [%w[aiden znorth]], store.listed_groups_of("znorth", first: 5).map { it.first_members.map(&:id) }
      assert_equal [%w[aiden znorth]], store.all_listed_groups(store.listed_contacts, first: 5).map { it.first_members.map(&:id) }
      assert_instance_of ProTacts::Group, store.groups_of("znorth").fetch(0)
      assert_instance_of ProTacts::Group, store.all_groups.fetch(0)
    end
  end

  # A tag lists only a group's first few, the contact's read taking
  # them off the sort keys and the whole list's off the listing it
  # sorted: the two agree with each other and with Contact#<=> — a
  # family name first, FN for a card with no N, the id behind both —
  # and every member is still counted.
  def test_a_group_read_for_a_tag_lists_its_first_few_in_a_lists_order
    cards = {
      "znorth" => ZED,
      "aiden" => AIDEN,
      "boole" => "BEGIN:VCARD\r\nVERSION:3.0\r\nN:Boole;Mary;;;\r\nFN:Mary Boole\r\nUID:boole\r\nEND:VCARD\r\n",
      "boole2" => "BEGIN:VCARD\r\nVERSION:3.0\r\nN:boole;George;;;\r\nFN:George Boole\r\nUID:boole2\r\nEND:VCARD\r\n",
    }
    with_store(cards) do |store|
      FixtureData.seed_group(store, name: "Everyone", members: cards.keys)
      expected = store.listed_contacts.sort.first(3).map(&:id)

      assert_equal %w[aiden boole boole2], expected
      [store.listed_groups_of("znorth", first: 3), store.all_listed_groups(store.listed_contacts, first: 3)].each do |groups|
        assert_equal 1, groups.length
        group = groups.fetch(0)
        assert_equal expected, group.first_members.map(&:id)
        assert_equal 4, group.members.length
      end
    end
  end

  # A card's sort key follows its name: a rename moves it in a tag's
  # first few as it moves in a list.
  def test_a_rename_moves_a_card_among_a_groups_first_few
    with_store({"znorth" => ZED, "aiden" => AIDEN}) do |store|
      FixtureData.seed_group(store, name: "Booles", members: %w[znorth aiden])

      store.put("znorth", ProTacts::VCard.new(ZED.sub("FN:Zed", "FN:Abe")))

      assert_equal %w[znorth], store.listed_groups_of("aiden", first: 1).fetch(0).first_members.map(&:id)
    end
  end

  def test_a_group_inspects_to_its_label_and_member_count
    with_store({"aiden" => AIDEN, "znorth" => ZED}) do |store|
      id = FixtureData.seed_group(store, name: "Household", members: %w[znorth aiden])
      nameless = store.create_group

      assert_equal %(#<ProTacts::Group id="#{id}" label="Household" members=2>), store.group(id).inspect
      assert_equal %(#<ProTacts::Group id="#{nameless}" label="#{nameless}" members=0>), store.group(nameless).inspect
    end
  end

  # The schema is the gate on the id's shape (below); what a group may
  # hold is the model's, since components replaced the group's lines:
  # an address or a note is all Store#set_group_components writes, and
  # no gate remains to pin.

  def test_a_joining_member_serves_the_group_and_is_logged
    with_store({"aiden" => AIDEN}) do |store|
      id = FixtureData.seed_group(store, members: [], lines: [HOUSEHOLD_ADDRESS])

      store.add_member(id, "aiden")
      store.add_member(id, "aiden")

      assert_includes store.contact("aiden").vcard.to_s, RENDERED_ADDRESS
      assert_equal %w[group put], store.changes_of("aiden").map(&:action)
      assert_equal [RENDERED_ADDRESS, store.contact("aiden").lent.fetch(0).marker_line],
                   store.changes_of("aiden").first.diff.added
    end
  end

  # An id is minted, never chosen, in the shape jj spells a change id:
  # an entity's twelve letters from k to z, drawn independently, so
  # that two creates in a row are two groups.
  def test_a_created_group_takes_a_change_id
    with_store do |store|
      ids = Array.new(8) { store.create_group }

      ids.each { assert_match(/\A[k-z]{12}\z/, it) }
      assert_equal ids.size, ids.uniq.size
    end
  end

  # The schema keeps a card and a group off one entity, whichever
  # arrives second and whether by insert or by moving an id.
  def test_the_schema_keeps_a_card_and_a_group_off_one_entity
    with_store({"aiden" => AIDEN}) do |store|
      db = database(store)
      card = card_row(store, "aiden").fetch(:entity_id)
      group = store.create_group(name: "Booles")

      assert_raises(Sequel::DatabaseError) { db[:groups].insert(id: card) }
      assert_raises(Sequel::DatabaseError) { db[:cards].insert(entity_id: group, id: "zed", vcard: ZED) }
      assert_raises(Sequel::DatabaseError) { db[:groups].where(id: group).update(id: card) }
      assert_raises(Sequel::DatabaseError) { db[:cards].where(id: "aiden").update(entity_id: group) }

      assert_equal [card], db[:cards].select_map(:entity_id)
      assert_equal [group], db[:groups].select_map(:id)
    end
  end

  # A card's entity is its own, minted rather than copied from the href
  # a client chose, and the schema holds every entity to that shape.
  def test_a_cards_entity_is_minted_apart_from_its_href
    with_store({"aiden" => AIDEN}) do |store|
      assert_match(/\A[k-z]{12}\z/, card_row(store, "aiden").fetch(:entity_id))
      assert_raises(Sequel::CheckConstraintViolation) { database(store)[:entities].insert(id: "aiden") }
      assert_raises(Sequel::CheckConstraintViolation) { database(store)[:entities].insert(id: "kxsv") }
    end
  end

  # The schema is the gate on the id's shape, the way it is the gate on
  # what a group may hold: nothing else stops a hand-written row from
  # taking a word, a hash, or a change id's letters in the wrong case.
  def test_the_schema_refuses_an_id_that_is_not_a_change_id
    with_store do |store|
      ["household", "abcd", "kxs", "kxsvv", "KXSV", "kx s"].each do |id|
        assert_raises(Sequel::ConstraintViolation) do
          database(store)[:groups].insert(id:, name: "Household")
        end
      end
    end
  end

  # A group may have no name — NULL, the one spelling of it. The empty
  # string is the other spelling the column would otherwise admit, and
  # it renders as a mark with nothing in it, so the schema refuses it.
  def test_a_group_may_be_nameless_but_not_named_nothing
    with_store do |store|
      id = store.create_group

      assert_nil database(store)[:groups].where(id:).sole.fetch(:name)
      assert_raises(Sequel::ConstraintViolation) { store.create_group(name: "") }
    end
  end

  # The fourth action value is the fan-out's (Store#fan_out); this pins
  # that the schema admits it, apart from anything the store writes.
  def test_the_change_log_admits_the_group_action
    with_store({"aiden" => AIDEN}) do |store|
      database(store)[:changes]
        .insert(card_id: "aiden", action: "group", etag: "\"x\"", diff: diff_json(added: ["NOTE:Gate code."]))

      change = store.changes.last
      assert_equal "group", change.action
      assert_equal ["NOTE:Gate code."], change.diff.added
    end
  end

  ## Authoring a group

  def test_a_group_reads_whole
    with_store({"aiden" => AIDEN, "znorth" => ZED}) do |store|
      id = FixtureData.seed_group(store, name: "Household", members: %w[znorth aiden], lines: [HOUSEHOLD_ADDRESS, HOUSEHOLD_NOTE])

      group = store.group(id)
      assert_equal "Household", group.label
      assert_equal [HOUSEHOLD], group.addresses
      assert_equal NOTE_TEXT, group.note
      assert_equal %w[aiden znorth], group.members
      assert_nil store.group("zzzz")
    end
  end

  def test_every_group_is_listed_by_id_under_its_label
    with_store do |store|
      named = store.create_group(name: "Household")
      nameless = store.create_group

      assert_equal({named => "Household", nameless => nameless}.sort.to_h,
                   store.all_groups.to_h { [it.id, it.label] })
    end
  end

  # The pickers' read: id, name and the same coalesced label a tag
  # shows, and how many are in a group rather than who — a nameless
  # group is its id here as everywhere, and one nobody is in counts
  # nought rather than going missing from the list.
  def test_group_choices_carry_the_label_and_a_member_count
    with_store({"aiden" => UUID_CARD}) do |store|
      named = store.create_group(name: "Household")
      nameless = store.create_group
      store.add_member(named, "aiden")

      assert_equal({named => ["Household", "Household", 1], nameless => [nil, nameless, 0]}.sort.to_h,
                   store.group_choices.to_h { [it.id, [it.name, it.label, it.member_count]] })
    end
  end

  # What a group lends is what every member serves, so setting it logs
  # a `group` entry on each (docs/plans/2026-09-09-group-edits-propagate.md,
  # "The fan-out").
  def test_setting_a_groups_components_reaches_every_member
    with_store({"aiden" => AIDEN, "znorth" => ZED}) do |store|
      id = FixtureData.seed_group(store, members: %w[aiden znorth], lines: [HOUSEHOLD_ADDRESS])

      edited = HOUSEHOLD.with(street: "8 Calculus Close")
      store.set_group_components(id, [edited], NOTE_TEXT)

      %w[aiden znorth].each do |member|
        assert_includes store.contact(member).vcard.to_s, RENDERED_EDITED_ADDRESS
        change = store.changes_of(member).first
        assert_equal "group", change.action
        assert_equal store.contact(member).etag, change.etag
        assert_equal [RENDERED_EDITED_ADDRESS, "NOTE:Shared · #{id}:\\nGate code 1854.",
                      store.contact(member).lent.fetch(0).marker_line], change.diff.added
      end
    end
  end

  # The one-note invariant is the schema's now — one notes row per
  # entity, its primary key — where set_group_lines' raise and
  # assert_one_note stood the guard; nothing remains to pin that a
  # hand-written pair of rows would not catch.

  def test_a_leaving_member_stops_serving_the_group_and_is_logged
    with_store({"aiden" => AIDEN}) do |store|
      id = FixtureData.seed_group(store, members: ["aiden"], lines: [HOUSEHOLD_ADDRESS])
      marker = store.contact("aiden").lent.fetch(0).marker_line

      store.remove_member(id, "aiden")

      assert_equal AIDEN, store.contact("aiden").vcard.to_s
      assert_equal [RENDERED_ADDRESS, marker], store.changes_of("aiden").first.diff.removed
    end
  end

  def test_a_deleted_group_takes_its_membership_and_lent_lines_away
    with_store({"aiden" => AIDEN, "znorth" => ZED}) do |store|
      id = FixtureData.seed_group(store, members: %w[aiden znorth], lines: [HOUSEHOLD_ADDRESS])
      marker = store.contact("aiden").lent.fetch(0).marker_line

      assert_equal [id], database(store)[:entities].where(id:).select_map(:id)

      assert store.delete_group(id)

      assert_nil store.group(id)
      assert_empty database(store)[:entities].where(id:).all
      %w[aiden znorth].each do |member|
        assert_equal [], store.groups_of(member).map(&:id)
        change = store.changes_of(member).first
        assert_equal "group", change.action
        assert_equal store.contact(member).etag, change.etag
        assert_equal [RENDERED_ADDRESS, marker], change.diff.removed
      end
    end
  end

  def test_deleting_a_sync_group_logs_its_members_whatever_their_bytes
    with_store({"aiden" => AIDEN}) do |store|
      id = FixtureData.seed_group(store, name: "sync:Alpha Chen", members: ["aiden"])

      store.delete_group(id)

      assert_equal %w[group put], store.changes_of("aiden").map(&:action)
    end
  end

  def test_deleting_a_group_that_lends_nothing_logs_no_member
    with_store({"aiden" => AIDEN}) do |store|
      id = FixtureData.seed_group(store, members: ["aiden"])

      store.delete_group(id)

      assert_equal %w[put], store.changes_of("aiden").map(&:action)
    end
  end

  def test_everyones_book_is_not_a_group_to_delete
    with_store({"aiden" => AIDEN}) do |store|
      id = FixtureData.seed_group(store, name: ProTacts::Group::EVERYONE, members: ["aiden"])

      assert_raises(ProTacts::Store::EveryonesBookName) { store.delete_group(id) }

      assert_equal [id], store.groups_of("aiden").map(&:id)
      assert_equal %w[put], store.changes_of("aiden").map(&:action)
    end
  end

  def test_deleting_a_group_nobody_has_is_no_delete
    with_store({"aiden" => AIDEN}) do |store|
      refute store.delete_group("nobody")
    end
  end

  JPEG = ProTacts::Contact.photo_of("\xFF\xD8\xFF\xE0\x00\x10JFIF\x00\xFF".b) #: ProTacts::Contact::Photo
  PNG = ProTacts::Contact.photo_of("\x89PNG\r\n\x1A\n\x00\x00\xFF".b) #: ProTacts::Contact::Photo

  # A group's photo is the page's alone: it reads back byte for byte
  # under its sniffed type, and no member's card moves for it.
  def test_a_group_photo_reads_back_and_reaches_no_card
    with_store({"aiden" => AIDEN}) do |store|
      id = FixtureData.seed_group(store, members: ["aiden"])

      store.set_group_photo(id, JPEG)

      assert store.group(id).photo
      assert_equal JPEG, store.group_photo(id)
      assert_equal AIDEN, store.contact("aiden").vcard.to_s
      assert_equal %w[put], store.changes_of("aiden").map(&:action)
    end
  end

  def test_a_group_photo_is_replaced_and_removed
    with_store do |store|
      id = FixtureData.seed_group(store, members: [])
      store.set_group_photo(id, JPEG)

      store.set_group_photo(id, PNG)
      assert_equal PNG, store.group_photo(id)

      store.remove_group_photo(id)
      refute store.group(id).photo
      assert_nil store.group_photo(id)
    end
  end

  def test_a_deleted_group_takes_its_photo_away
    with_store do |store|
      id = FixtureData.seed_group(store, members: [])
      store.set_group_photo(id, JPEG)

      store.delete_group(id)

      assert_nil store.group_photo(id)
    end
  end

  def test_a_regroup_leaves_and_joins
    with_store({"aiden" => AIDEN}) do |store|
      left = FixtureData.seed_group(store, members: ["aiden"], lines: [HOUSEHOLD_ADDRESS])
      joined = FixtureData.seed_group(store, members: [])

      store.regroup("aiden", join: [joined], leave: [left])

      assert_equal [joined], store.groups_of("aiden").map(&:id)
      assert_equal AIDEN, store.contact("aiden").vcard.to_s
    end
  end

  def test_a_regroup_creates_the_groups_it_names_and_joins_them
    with_store({"aiden" => AIDEN}) do |store|
      store.regroup("aiden", join: [], leave: [], create: ["Clarks", "Booles"])

      assert_equal ["Booles", "Clarks"], store.groups_of("aiden").map(&:label).sort
    end
  end

  # Nothing a client downloads moved, so nothing is logged: a group
  # that lends nothing composes nothing into a new member, its name
  # included.
  def test_writes_that_move_no_served_card_log_nothing
    with_store({"aiden" => AIDEN}) do |store|
      id = FixtureData.seed_group(store, members: [], lines: [])

      store.add_member(id, "aiden")
      store.rename_group(id, name: "Household")
      store.rename_group(id, name: " ")

      assert_equal ["put"], store.changes_of("aiden").map(&:action)
      assert_equal id, store.group(id).label
    end
  end

  # A lending group's label heads its note section and names its
  # version marker on every member's card, so a rename moves each one.
  def test_renaming_a_lending_group_logs_every_member
    with_store({"aiden" => AIDEN}) do |store|
      id = FixtureData.seed_group(store, members: ["aiden"], lines: [HOUSEHOLD_ADDRESS, HOUSEHOLD_NOTE])
      marker = store.contact("aiden").lent.fetch(0).marker_line
      sequence = store.latest_sequence

      store.rename_group(id, name: "Booles")

      assert_equal sequence + 1, store.latest_sequence
      change = store.changes_of("aiden").first
      assert_equal "group", change.action
      assert_equal store.contact("aiden").etag, change.etag
      assert_equal ["NOTE:Shared · #{id}:\\nGate code 1854.", marker], change.diff.removed
      assert_equal ["NOTE:Shared · Booles:\\nGate code 1854.", store.contact("aiden").lent.fetch(0).marker_line],
                   change.diff.added
    end
  end

  ## The group change log

  # Every primitive, in the order a hand would write them, ending in
  # a delete whose tombstone carries the whole group — the card
  # tombstone's bargain, the entry being the only record left of what
  # was here.
  def test_every_group_write_is_logged
    with_store({"aiden" => AIDEN}) do |store|
      id = store.create_group(name: "Booles")
      store.set_group_components(id, [HOUSEHOLD], nil)
      store.add_member(id, "aiden")
      store.rename_group(id, name: "The Booles")
      store.remove_member(id, "aiden")
      store.delete_group(id)

      entries = store.group_changes_of(id)
      assert_equal %w[delete leave rename join lines create], entries.map(&:action)
      assert_equal({"name" => "Booles"}, entries.fetch(5).detail)
      assert_equal [RENDERED_ADDRESS], entries.fetch(4).detail.fetch("added")
      assert_equal [], entries.fetch(4).detail.fetch("removed")
      assert_equal "aiden", entries.fetch(3).detail.fetch("card")
      assert_equal({"was" => "Booles", "name" => "The Booles"}, entries.fetch(2).detail)
      assert_equal "aiden", entries.fetch(1).detail.fetch("card")
      assert_equal(
        {"name" => "The Booles", "lines" => [RENDERED_ADDRESS], "members" => []},
        entries.fetch(0).detail,
      )
    end
  end

  def test_a_group_change_is_stamped_when_it_is_logged
    with_store do |store|
      store.create_group
      assert_match TIMESTAMP, store.group_changes_of(store.all_groups.fetch(0).id).fetch(0).created_at
    end
  end

  # The log records what happened, not that a save was asked
  # (docs/plans/2026-09-23-group-change-log.md, "One entry per
  # primitive") — the cards' log's own opposite bargain, nothing
  # syncing from this one to miss a change.
  def test_writes_that_move_nothing_of_the_group_log_nothing
    with_store({"aiden" => AIDEN, "znorth" => ZED}) do |store|
      id = store.create_group(name: "Booles")
      store.set_group_components(id, [HOUSEHOLD], nil)
      store.add_member(id, "aiden")
      logged = store.group_changes_of(id).length

      store.rename_group(id, name: "Booles")
      store.set_group_components(id, [HOUSEHOLD], nil)
      store.add_member(id, "aiden")
      store.remove_member(id, "znorth")
      store.edit_group(id, name: "Booles", addresses: [HOUSEHOLD], note: nil)
      store.edit_members(id, join: [], leave: ["znorth"])

      assert_equal logged, store.group_changes_of(id).length
    end
  end

  # A pure reorder moved every member's composed card — the fan-out
  # logs them — so it is a real entry, though the multiset difference
  # sees no line move at all.
  # A pure reorder of the addresses is an entry with an empty diff —
  # the multiset difference cannot see it, but the lending order moved
  # every member's composed card, so it is a real write.
  def test_a_reorder_of_a_groups_addresses_is_an_entry_with_an_empty_diff
    with_store({"aiden" => AIDEN}) do |store|
      other = HOUSEHOLD.with(street: "9 Calculus Close", label: "work")
      id = FixtureData.seed_group(store, lines: [HOUSEHOLD_ADDRESS, "ADR;TYPE=work:;;9 Calculus Close;London;England;NW1 1AB;United Kingdom"])

      store.set_group_components(id, [other, HOUSEHOLD], nil)

      entry = store.group_changes_of(id).first
      assert_equal "lines", entry.action
      assert_equal [], entry.detail.fetch("added")
      assert_equal [], entry.detail.fetch("removed")
    end
  end

  # The composites log as the primitives they run, in the order the
  # transaction made them — an editor save read in the history as
  # exactly the moves it made.
  def test_an_edit_groups_save_logs_each_move_in_the_order_it_made_them
    with_store({"aiden" => AIDEN, "znorth" => ZED}) do |store|
      id = FixtureData.seed_group(store, name: "Booles", members: ["aiden"], lines: [HOUSEHOLD_ADDRESS])

      store.edit_group(id, name: "The Booles", addresses: [], note: NOTE_TEXT)
      store.edit_members(id, join: ["znorth"], leave: ["aiden"])

      assert_equal %w[join leave lines rename create], store.group_changes_of(id).map(&:action)
    end
  end

  def test_a_rename_to_nameless_is_logged_with_a_null_name
    with_store do |store|
      id = store.create_group(name: "Booles")

      store.rename_group(id, name: " ")

      assert_equal({"was" => "Booles", "name" => nil}, store.group_changes_of(id).first.detail)
    end
  end

  # A member's PUT that rewrites what its group lends is a write to the
  # group like the admin's, logged as #set_group_components logs one:
  # its address and its note in one entry, the PUT being one write.
  def test_a_members_edit_of_what_its_group_lends_is_logged
    with_store({"aiden" => AIDEN}) do |store|
      id = FixtureData.seed_group(store, members: ["aiden"], lines: [HOUSEHOLD_ADDRESS, HOUSEHOLD_NOTE])
      served = store.contact("aiden").vcard.to_s

      store.put("aiden", vcard(served.sub(RENDERED_ADDRESS, RENDERED_EDITED_ADDRESS).sub("1854", "1912")))

      entries = store.group_changes_of(id)
      assert_equal %w[lines create], entries.map(&:action)
      assert_equal({"added" => [RENDERED_EDITED_ADDRESS, "NOTE:Gate code 1912."],
                    "removed" => [RENDERED_ADDRESS, HOUSEHOLD_NOTE]}, entries.first.detail)
    end
  end

  # A PUT of what the member downloaded edits nothing, and a markerless
  # one is refused the group's rows: neither moves a line to log.
  def test_a_members_put_that_moves_no_lent_line_logs_nothing_of_the_group
    with_store({"aiden" => AIDEN}) do |store|
      id = FixtureData.seed_group(store, members: ["aiden"], lines: [HOUSEHOLD_ADDRESS, HOUSEHOLD_NOTE])

      store.put("aiden", vcard(store.contact("aiden").vcard.to_s))
      store.put("aiden", vcard(AIDEN))

      assert_equal %w[create], store.group_changes_of(id).map(&:action)
    end
  end

  # A group id and not a foreign key, the card log's reason: the
  # history outlives the group and ends in its tombstone.
  def test_a_deleted_groups_changes_still_read
    with_store do |store|
      id = store.create_group(name: "Booles")
      store.delete_group(id)

      assert_equal %w[delete create], store.group_changes_of(id).map(&:action)
    end
  end

  ## Books

  YUKI = AIDEN.sub("FN:Aiden", "FN:Yuki").sub("UID:aiden", "UID:yuki") #: String

  # A card in `sync:*` is everyone's, one in `sync:<name>` that user's
  # alone, and one in any other group nobody's
  # (docs/plans/2026-09-12-per-user-books.md).
  def test_a_book_is_everyones_cards_and_the_users_own
    with_store({"aiden" => AIDEN, "znorth" => ZED, "yuki" => YUKI}) do |store|
      FixtureData.seed_group(store, name: "sync:*", members: ["aiden"])
      FixtureData.seed_group(store, name: "sync:Alpha Chen", members: %w[aiden znorth])
      FixtureData.seed_group(store, name: "Household", members: ["yuki"])

      assert_equal Set["aiden", "znorth"], store.book_cards("Alpha Chen")
      assert_equal Set["aiden"], store.book_cards("Zoë Chen")
    end
  end

  # A case variant, or the prefix spelled another way, is some other
  # group.
  def test_a_book_matches_its_group_name_exactly
    with_store({"aiden" => AIDEN, "znorth" => ZED, "yuki" => YUKI}) do |store|
      FixtureData.seed_group(store, name: "sync:Alpha Chen", members: ["aiden"])
      FixtureData.seed_group(store, name: "sync:alpha chen", members: ["znorth"])
      FixtureData.seed_group(store, name: "SYNC:Alpha Chen", members: ["yuki"])

      assert_equal Set["aiden"], store.book_cards("Alpha Chen")
    end
  end

  # A named book is the named group's, and the login's own group moves
  # to the name with its members logged, so a client hears of nothing
  # but the rename (docs/plans/2026-09-16-book-names.md).
  def test_a_named_book_takes_its_group_along
    with_store({"aiden" => AIDEN, "znorth" => ZED}) do |store|
      id = FixtureData.seed_group(store, name: "sync:alpha@example.com", members: ["aiden"])

      store.name_book("alpha@example.com", "Alpha Chen")

      assert_equal "sync:Alpha Chen", store.group(id).name
      assert_equal "Alpha Chen", store.book_name("alpha@example.com")
      assert_equal Set["aiden"], store.book_cards("alpha@example.com")
      assert_equal %w[group put], store.changes_of("aiden").map(&:action)

      store.name_book("alpha@example.com", " ")

      assert_equal "sync:alpha@example.com", store.group(id).name
      assert_equal "alpha@example.com", store.book_name("alpha@example.com")
      assert_equal Set["aiden"], store.book_cards("alpha@example.com")
    end
  end

  def test_a_book_is_named_before_its_group_exists
    with_store({"aiden" => AIDEN}) do |store|
      store.name_book("alpha@example.com", "Alpha Chen")
      FixtureData.seed_group(store, name: "sync:Alpha Chen", members: ["aiden"])

      assert_equal Set["aiden"], store.book_cards("alpha@example.com")
    end
  end

  # Another login's name would share a book, and `*` is everyone's.
  def test_a_book_name_is_one_logins
    with_store do |store|
      store.name_book("alpha@example.com", "Alpha Chen")
      store.name_book("alpha@example.com", "Alpha Chen")

      assert_raises(Sequel::UniqueConstraintViolation) { store.name_book("zoe@example.com", "Alpha Chen") }
      assert_raises(ProTacts::Store::EveryonesBookName) { store.name_book("zoe@example.com", "*") }
      assert_equal "zoe@example.com", store.book_name("zoe@example.com")
    end
  end

  # The put's own entry is the card's arrival in every book, so the join
  # logs nothing beside it.
  def test_a_client_create_joins_everyones_book
    with_store do |store|
      store.put("aiden", vcard(AIDEN), client: true)
      store.put("znorth", vcard(ZED), client: true)

      assert_equal Set["aiden", "znorth"], store.book_cards("Zoë Chen")
      assert_equal ["sync:*"], store.all_groups.map(&:name)
      assert_equal ["put"], store.changes_of("aiden").map(&:action)
    end
  end

  def test_a_client_rewrite_joins_nothing
    with_store({"aiden" => AIDEN}) do |store|
      store.put("aiden", vcard(AIDEN), client: true)

      assert_empty store.book_cards("Alpha Chen")
    end
  end

  # Everyone's book holds every card and lends nothing, so reading one
  # contact reads nothing of it — not its row, and not its members.
  def test_reading_a_contact_does_not_load_a_group_that_lends_nothing
    with_store({"aiden" => AIDEN}) do |store|
      everyone = FixtureData.seed_group(store, name: ProTacts::Group::EVERYONE, members: ["aiden"])
      log = QueryLog.new
      FixtureData.database(store).loggers << log

      store.contact("aiden")

      refute(log.queries.any? { it.include?(everyone) }, log.queries.join("\n"))
    end
  end

  # Everything Sequel logs, which is how the reads themselves are
  # inspected.
  class QueryLog
    attr_reader :queries

    def initialize
      @queries = []
    end

    def info(message)
      @queries << message
    end
    alias_method :error, :info
  end

  # A `sync:` group can lend lines like any other, and the logged etag
  # is the card as the book serves it.
  def test_a_client_create_is_logged_as_its_book_serves_it
    with_store do |store|
      FixtureData.seed_group(store, name: "sync:*", lines: [HOUSEHOLD_NOTE])

      contact = store.put("aiden", vcard(AIDEN), client: true)

      assert_includes contact.vcard.to_s, "NOTE:Shared · sync:*:\\nGate code 1854."
      assert_equal store.contact("aiden").etag, store.changes_of("aiden").first.etag
    end
  end

  # Joining or leaving moves no bytes when the group lends nothing, but
  # it moves the card between books, which a sync token hears of only
  # through the log. Joining twice is still joining once.
  def test_joining_and_leaving_a_sync_group_is_logged
    with_store({"aiden" => AIDEN}) do |store|
      id = FixtureData.seed_group(store, name: "sync:Alpha Chen")

      store.add_member(id, "aiden")
      store.add_member(id, "aiden")
      store.remove_member(id, "aiden")
      store.remove_member(id, "aiden")

      assert_equal %w[group group put], store.changes_of("aiden").map(&:action)
    end
  end

  # Into a book by a rename, and between books by #name_book, the one
  # way a book's group is renamed.
  def test_a_rename_into_or_between_books_logs_every_member
    with_store({"aiden" => AIDEN, "znorth" => ZED}) do |store|
      id = FixtureData.seed_group(store, name: "Household", members: %w[aiden znorth])

      store.rename_group(id, name: "sync:alpha@example.com")
      store.rename_group(id, name: "sync:alpha@example.com")
      store.name_book("alpha@example.com", "Alpha Chen")

      %w[aiden znorth].each do
        assert_equal %w[group group put], store.changes_of(it).map(&:action)
      end
    end
  end

  # A book's group keeps its name: out of `sync:` or between two such
  # names, and everyone's book above all, which would tell every
  # client to drop every card.
  def test_a_books_group_refuses_a_rename
    with_store({"aiden" => AIDEN}) do |store|
      everyone = FixtureData.seed_group(store, name: ProTacts::Group::EVERYONE, members: %w[aiden])
      alpha = store.create_group(name: "sync:Alpha Chen")

      assert_raises(ProTacts::Store::SyncGroupRename) { store.rename_group(everyone, name: "Everyone") }
      assert_raises(ProTacts::Store::SyncGroupRename) { store.rename_group(everyone, name: " ") }
      assert_raises(ProTacts::Store::SyncGroupRename) { store.rename_group(alpha, name: "sync:Zoë Chen") }
      assert_raises(ProTacts::Store::SyncGroupRename) do
        store.edit_group(everyone, name: "Everyone", addresses: [], note: nil)
      end

      assert_equal ProTacts::Group::EVERYONE, store.group(everyone).name
      assert_equal "sync:Alpha Chen", store.group(alpha).name
      assert_equal %w[put], store.changes_of("aiden").map(&:action)
    end
  end

  # Keeping the name it has is no rename, which every group edit does.
  def test_a_books_group_keeps_its_name_through_an_edit
    with_store({"aiden" => AIDEN}) do |store|
      everyone = FixtureData.seed_group(store, name: ProTacts::Group::EVERYONE, members: %w[aiden])

      store.edit_group(everyone, name: ProTacts::Group::EVERYONE, addresses: [], note: NOTE_TEXT)

      assert_equal ProTacts::Group::EVERYONE, store.group(everyone).name
      assert_equal [HOUSEHOLD_NOTE], store.group(everyone).composed_lines
    end
  end

  # A name is one group's (db/migrations/008_group_names.rb). Nameless
  # groups are the exception, and a group keeping the name it has is no
  # collision with itself — every group edit rewrites the name it found
  # (#edit_group).
  def test_a_name_is_one_groups_and_nameless_groups_are_any_number
    with_store do |store|
      household = store.create_group(name: "Household")
      store.create_group(name: "sync:Alpha Chen")
      store.create_group
      other = store.create_group

      assert_raises(Sequel::UniqueConstraintViolation) { store.create_group(name: "Household") }
      assert_raises(Sequel::UniqueConstraintViolation) { store.rename_group(other, name: "sync:Alpha Chen") }
      assert_nil store.group(other).name

      store.rename_group(household, name: "Household")

      assert_equal "Household", store.group(household).name
    end
  end

  ## Subtracting what a group lends

  # The member's own address, deliberately unlike the group's so a
  # stored line and a lent one are told apart by their bytes.
  OWN_ADDRESS = "ADR:;;1 Long Road;;;;" #: String
  # The group's address as a client sends it back changed — one digit,
  # so nothing but the value moved.
  EDITED_ADDRESS = HOUSEHOLD_ADDRESS.sub("7 Calculus", "8 Calculus") #: String
  RENDERED_EDITED_ADDRESS = EDITED_ADDRESS.sub("ADR;TYPE=home:", "ADR;TYPE=HOME:") #: String
  # The group's lines as macOS returns them on a card whose address and
  # note nobody edited: the parameter name lowercased, its value
  # uppercased, `pref` filled in, an unmodeled parameter dropped, and
  # every value byte-identical (docs/apple-contacts.md, "The client
  # rewrites every card it touches" and "An annotation survives only on
  # its own line").
  RESERIALIZED_ADDRESS = HOUSEHOLD_ADDRESS.sub("ADR;TYPE=home:", "ADR;type=HOME;type=pref:") #: String
  # The same address lent with no type on it, which is a shape the
  # round trip leaves alone.
  UNTYPED_ADDRESS = HOUSEHOLD_ADDRESS.sub("ADR;TYPE=home:", "ADR:") #: String
  TAGGED_NOTE = HOUSEHOLD_NOTE.sub("NOTE:", "NOTE;LANGUAGE=en:") #: String

  # The round trip the whole composition rests on: a member PUTs back
  # what it downloaded, and what is stored is the card it was composed
  # from — the group's lines in the served card, in the index nowhere
  # (docs/plans/2026-08-24-vcard-storage-and-groups.md).
  def test_a_members_put_of_its_served_card_stores_what_it_started_with
    with_store({"aiden" => AIDEN}) do |store|
      FixtureData.seed_group(store, members: ["aiden"], lines: [HOUSEHOLD_ADDRESS, HOUSEHOLD_NOTE])
      served = store.contact("aiden").vcard.to_s

      contact = store.put("aiden", vcard(served))

      assert_equal AIDEN, card_row(store, "aiden").fetch(:vcard)
      assert_equal served, contact.vcard.to_s
      refute_includes indexed_names(store, "aiden"), "ADR"
    end
  end

  # Both subtractions in one write, and the composition puts them back
  # in the order it always does: the group's lines, then the birthday.
  def test_a_put_subtracts_the_birthday_and_the_lent_lines_together
    born = AIDEN.sub("FN:Aiden\r\n", "FN:Aiden\r\nBDAY:1985-12-10\r\n")

    with_store({"aiden" => born}) do |store|
      FixtureData.seed_group(store, members: ["aiden"], lines: [HOUSEHOLD_ADDRESS])
      served = store.contact("aiden").vcard.to_s

      store.put("aiden", vcard(served))

      assert_equal AIDEN, card_row(store, "aiden").fetch(:vcard)
      assert_equal served, store.contact("aiden").vcard.to_s
    end
  end

  # A member's own address of the name its group lends keeps its
  # place: the subtraction takes the lent copy and moves nothing else,
  # which is what lets the round trip hold for a member that carries
  # an address of its own beside the group's.
  def test_a_members_own_address_survives_the_subtraction_in_place
    own = ProTacts::Contact::Address.new(
      po_box: "", extended: "", street: "1 Long Road", locality: "", region: "", postal_code: "", country: ""
    )

    with_store({"aiden" => AIDEN}) do |store|
      store.put("aiden", vcard(AIDEN.sub("END:VCARD\r\n", "#{OWN_ADDRESS}\r\nEND:VCARD\r\n")))
      FixtureData.seed_group(store, members: ["aiden"], lines: [HOUSEHOLD_ADDRESS])
      served = store.contact("aiden").vcard.to_s

      store.put("aiden", vcard(served))

      assert_equal AIDEN, card_row(store, "aiden").fetch(:vcard)
      assert_equal [own], store.contact("aiden").addresses
      assert_equal served, store.contact("aiden").vcard.to_s
    end
  end

  # A group's labels as the editor takes them — `other` is a word it
  # offers (Address.label_words) — come back from a member's untouched
  # PUT as the addresses they were lent as, however often the client
  # syncs: nothing lands on the member, the group keeps its words, and
  # the etag holds (Address.canonical_label).
  def test_lent_labels_survive_repeated_untouched_puts
    lent = [["1 Main St", "other"], ["2 Side St", "Home"]].map { |street, label|
      ProTacts::Contact::Address.new(
        po_box: "", extended: "", street:, locality: "", region: "", postal_code: "", country: "", label:
      )
    }

    with_store({"aiden" => AIDEN, "znorth" => ZED}) do |store|
      group = store.create_group(name: "House", members: %w[aiden znorth])
      store.set_group_components(group, lent, nil)
      etag = store.contact("aiden").etag

      3.times do
        after = store.put("aiden", vcard(store.contact("aiden").vcard.to_s), client: true)

        assert_empty after.addresses
        assert_equal etag, after.etag
      end
      assert_equal %w[Other home], store.group(group).addresses.map(&:label)
      assert_empty sentry_messages
    end
  end

  # The same through the rows: whatever addresses a member and its
  # group hold, the group's come back from the store as they went in,
  # and the served card put back untouched leaves both and the etag
  # where they were (EditedContactTest holds the decomposition alone).
  def test_an_untouched_put_of_any_served_card_changes_nothing
    with_store({"aiden" => AIDEN, "znorth" => ZED}) do |store|
      group = store.create_group(name: "House", members: %w[aiden znorth])
      Hegel.test(test_cases: 200) do |tc|
        own = tc.draw(arrays(addresses, max_size: 2))
        lent = tc.draw(arrays(addresses, max_size: 3))
        # Nothing lent while the member's own go in, or an own address
        # equal to a lent one would be read as the group's.
        store.set_group_components(group, [], nil)
        store.put("aiden", ProTacts::Admin::CardForm.composed_card(vcard(AIDEN), own, nil))
        store.set_group_components(group, lent, nil)
        served = store.contact("aiden")
        # The setup's put replaces the last case's addresses with new
        # ones, which reports the ids it drops; only the untouched put
        # is under test.
        clear_sentry_events

        after = store.put("aiden", served.vcard, client: true)

        assert_equal lent, store.group(group).addresses
        assert_equal own, after.addresses
        assert_equal served.etag, after.etag
        assert_empty sentry_messages
      end
    end
  end

  # An edit to a shared value is an edit to the group's component: the
  # row takes the new address, the member holds none of it, and the
  # served card carries one copy rather than the member's beside the
  # group's (docs/plans/2026-09-09-group-edits-propagate.md).
  def test_an_edited_lent_line_becomes_the_groups_line
    with_store({"aiden" => AIDEN}) do |store|
      group = FixtureData.seed_group(store, members: ["aiden"], lines: [HOUSEHOLD_ADDRESS])
      served = store.contact("aiden").vcard.to_s

      store.put("aiden", vcard(served.sub(RENDERED_ADDRESS, RENDERED_EDITED_ADDRESS)))

      assert_equal [RENDERED_EDITED_ADDRESS], lent_lines(store, group)
      assert_equal AIDEN, card_row(store, "aiden").fetch(:vcard)
      composed = store.contact("aiden").vcard.to_s
      assert_includes composed, RENDERED_EDITED_ADDRESS
      refute_includes composed, RENDERED_ADDRESS
      assert_empty sentry_messages
    end
  end

  # The round trip as a real client makes it: macOS re-serializes every
  # line of every card it touches, so the group's address comes back
  # spelled its way on an address nobody edited. Matching bytes would
  # call that an edit and materialize the group's line into the
  # member's own card, which is what the composition exists to prevent.
  def test_a_reserialized_lent_line_is_still_the_groups
    with_store({"aiden" => AIDEN}) do |store|
      FixtureData.seed_group(store, members: ["aiden"], lines: [HOUSEHOLD_ADDRESS])
      served = store.contact("aiden").vcard.to_s

      store.put("aiden", vcard(served.sub(RENDERED_ADDRESS, RESERIALIZED_ADDRESS)))

      assert_equal AIDEN, card_row(store, "aiden").fetch(:vcard)
      assert_equal served, store.contact("aiden").vcard.to_s
      assert_empty sentry_messages
    end
  end

  # The same for a note, whose re-serialization is a parameter the
  # client does not model going missing.
  def test_a_lent_note_stripped_of_its_parameter_is_still_the_groups
    with_store({"aiden" => AIDEN}) do |store|
      FixtureData.seed_group(store, members: ["aiden"], lines: [TAGGED_NOTE])
      served = store.contact("aiden").vcard.to_s

      store.put("aiden", vcard(served.sub(TAGGED_NOTE, HOUSEHOLD_NOTE)))

      assert_equal AIDEN, card_row(store, "aiden").fetch(:vcard)
      assert_equal served, store.contact("aiden").vcard.to_s
      assert_empty sentry_messages
    end
  end

  # Relabelling a shared address is an edit to the shared component,
  # and the label travels with the value: the group's address carries
  # the label the client sent, whatever spelling it arrived under
  # (the plan's "Matching what comes back").
  def test_a_relabeled_lent_line_relabels_the_groups_line
    relabeled = HOUSEHOLD_ADDRESS.sub("ADR;TYPE=home:", "ADR;type=WORK;type=pref:")
    rendered = "ADR;TYPE=WORK:;;7 Calculus Close;London;England;NW1 1AB;United Kingdom"

    with_store({"aiden" => AIDEN}) do |store|
      group = FixtureData.seed_group(store, members: ["aiden"], lines: [HOUSEHOLD_ADDRESS])
      served = store.contact("aiden").vcard.to_s

      store.put("aiden", vcard(served.sub(RENDERED_ADDRESS, relabeled)))

      assert_equal [rendered], lent_lines(store, group)
      assert_equal AIDEN, card_row(store, "aiden").fetch(:vcard)
      assert_includes store.contact("aiden").vcard.to_s, rendered
      assert_empty sentry_messages
    end
  end

  # An untyped line comes back untyped: the client invents no type to
  # fill the gap (docs/apple-contacts.md, "An address type the client
  # cannot model becomes a custom label").
  def test_an_untyped_lent_line_comes_back_untyped
    with_store({"aiden" => AIDEN}) do |store|
      FixtureData.seed_group(store, members: ["aiden"], lines: [UNTYPED_ADDRESS])
      served = store.contact("aiden").vcard.to_s

      store.put("aiden", vcard(served))

      assert_equal AIDEN, card_row(store, "aiden").fetch(:vcard)
      assert_equal served, store.contact("aiden").vcard.to_s
      assert_empty sentry_messages
    end
  end

  # Which is what makes labelling one an edit like any other relabel:
  # the type it arrives with is the member's, nobody else having put
  # one there.
  def test_a_label_on_an_untyped_lent_line_labels_the_groups_line
    labeled = UNTYPED_ADDRESS.sub("ADR:", "ADR;type=HOME;type=pref:")

    with_store({"aiden" => AIDEN}) do |store|
      group = FixtureData.seed_group(store, members: ["aiden"], lines: [UNTYPED_ADDRESS])
      served = store.contact("aiden").vcard.to_s

      store.put("aiden", vcard(served.sub(UNTYPED_ADDRESS, labeled)))

      assert_equal [RENDERED_ADDRESS], lent_lines(store, group)
      assert_equal AIDEN, card_row(store, "aiden").fetch(:vcard)
      assert_includes store.contact("aiden").vcard.to_s, RENDERED_ADDRESS
      assert_empty sentry_messages
    end
  end

  # The label goes with the address it was made from: left behind, it
  # would be a label in the member's card naming nothing. A type no
  # field models reads back as the same word whether the client sends
  # it as a TYPE or as an X-ABLabel — the one label either spelling
  # reads (docs/plans/2026-10-25-contacts-on-entities.md, "Matching
  # what comes back").
  def test_a_lent_type_the_client_made_a_label_of_comes_back_unedited
    domestic = HOUSEHOLD_ADDRESS.sub("ADR;TYPE=home:", "ADR;TYPE=dom:")
    labeled = domestic.sub("ADR;TYPE=dom:", "item1.ADR:") + "\r\nitem1.X-ABLabel:dom"
    rendered = ["item1.ADR:;;7 Calculus Close;London;England;NW1 1AB;United Kingdom", "item1.X-ABLabel:dom"]

    with_store({"aiden" => AIDEN, "znorth" => ZED}) do |store|
      group = FixtureData.seed_group(store, members: %w[aiden znorth], lines: [domestic])
      served = store.contact("aiden").vcard.to_s

      store.put("aiden", vcard(served.sub(rendered.join("\r\n"), labeled)))

      assert_equal rendered, lent_lines(store, group)
      assert_equal AIDEN, card_row(store, "aiden").fetch(:vcard)
      assert_equal ["put"], store.changes_of("znorth").map(&:action)
      assert_empty sentry_messages
    end
  end

  # An edit still reads as one through the re-serialization it arrives
  # wrapped in: the value moved, and the spelling around it is what the
  # comparison sees past.
  def test_an_edit_survives_the_reserialization_it_arrives_in
    edited = RESERIALIZED_ADDRESS.sub("7 Calculus", "8 Calculus")

    with_store({"aiden" => AIDEN}) do |store|
      group = FixtureData.seed_group(store, members: ["aiden"], lines: [HOUSEHOLD_ADDRESS])
      served = store.contact("aiden").vcard.to_s

      store.put("aiden", vcard(served.sub(RENDERED_ADDRESS, edited)))

      assert_equal [RENDERED_EDITED_ADDRESS], lent_lines(store, group)
      assert_equal AIDEN, card_row(store, "aiden").fetch(:vcard)
      assert_includes store.contact("aiden").vcard.to_s, RENDERED_EDITED_ADDRESS
      assert_empty sentry_messages
    end
  end

  # A deletion leaves the group: the row goes, so the next read
  # composes nothing back in and the member serves what it stores.
  # Consistent with an edit, and the plan's open question decided —
  # a member either inherits or does not, negative overrides included
  # (docs/plans/2026-09-09-group-edits-propagate.md, "The open
  # question, decided").
  def test_a_deleted_lent_line_leaves_the_group
    with_store({"aiden" => AIDEN}) do |store|
      group = FixtureData.seed_group(store, members: ["aiden"], lines: [HOUSEHOLD_ADDRESS])
      served = store.contact("aiden").vcard.to_s

      store.put("aiden", vcard(served.sub("#{RENDERED_ADDRESS}\r\n", "")))

      assert_empty lent_lines(store, group)
      assert_equal AIDEN, card_row(store, "aiden").fetch(:vcard)
      assert_equal AIDEN, store.contact("aiden").vcard.to_s
      assert_empty sentry_messages
    end
  end

  ## The fan-out

  # The whole point of propagating: one member's edit is what every
  # other member serves, and each of them is told so. The writer gets
  # no `group` entry — its own `put` entry already carries the
  # composition (docs/plans/2026-09-09-group-edits-propagate.md, "The
  # fan-out").
  def test_an_edit_reaches_every_other_member
    with_store({"aiden" => AIDEN, "znorth" => ZED}) do |store|
      FixtureData.seed_group(store, members: %w[aiden znorth], lines: [HOUSEHOLD_ADDRESS])
      served = store.contact("aiden").vcard.to_s
      marker = store.contact("aiden").lent.fetch(0).marker_line

      store.put("aiden", vcard(served.sub(RENDERED_ADDRESS, RENDERED_EDITED_ADDRESS)))

      assert_includes store.contact("znorth").vcard.to_s, RENDERED_EDITED_ADDRESS
      fanned = store.changes_of("znorth").first
      assert_equal "group", fanned.action
      assert_equal store.contact("znorth").etag, fanned.etag
      assert_equal [RENDERED_EDITED_ADDRESS, store.contact("znorth").lent.fetch(0).marker_line], fanned.diff.added
      assert_equal [RENDERED_ADDRESS, marker], fanned.diff.removed
      assert_equal "put", store.changes_of("aiden").first.action
    end
  end

  # A deletion fans out the same way, its diff the line every other
  # member just lost.
  def test_a_deletion_reaches_every_other_member
    with_store({"aiden" => AIDEN, "znorth" => ZED}) do |store|
      FixtureData.seed_group(store, members: %w[aiden znorth], lines: [HOUSEHOLD_ADDRESS])
      served = store.contact("aiden").vcard.to_s
      marker = store.contact("aiden").lent.fetch(0).marker_line

      store.put("aiden", vcard(served.sub("#{RENDERED_ADDRESS}\r\n", "")))

      assert_equal ZED, store.contact("znorth").vcard.to_s
      fanned = store.changes_of("znorth").first
      assert_equal "group", fanned.action
      assert_equal [RENDERED_ADDRESS, marker], fanned.diff.removed
      assert_empty fanned.diff.added
    end
  end

  # The incident the marker answers: a phone re-pushing its local
  # book after an iOS update, holding the member's card from before
  # the group had its address. No marker vouches for the group's
  # rows, so the missing line is not believed a deletion — the
  # household keeps its address, no other member's card moves, and
  # the arrival report says what was refused
  # (docs/plans/2026-11-03-a-version-marker-guards-lent-lines.md).
  def test_a_markerless_put_cannot_delete_the_groups_address
    with_store({"aiden" => AIDEN, "znorth" => ZED}) do |store|
      FixtureData.seed_group(store, members: %w[aiden znorth], lines: [HOUSEHOLD_ADDRESS])

      store.put("aiden", vcard(AIDEN))

      assert_includes store.contact("aiden").vcard.to_s, RENDERED_ADDRESS
      assert_includes store.contact("znorth").vcard.to_s, RENDERED_ADDRESS
      assert_equal %w[put], store.changes_of("znorth").map(&:action)
      assert_equal %w[put put], store.changes_of("aiden").map(&:action)
    end
  end

  # A member returning what it downloaded moves no group line, so
  # nobody else is told anything: an entry per member of the group
  # rather than per member the edit moved would have every client
  # re-fetch a card that reads the same.
  def test_an_unchanged_round_trip_fans_out_nothing
    with_store({"aiden" => AIDEN, "znorth" => ZED}) do |store|
      FixtureData.seed_group(store, members: %w[aiden znorth], lines: [HOUSEHOLD_ADDRESS])

      store.put("aiden", vcard(store.contact("aiden").vcard.to_s))

      assert_equal ["put"], store.changes_of("znorth").map(&:action)
    end
  end

  # Both halves land together or neither does: the group's row is
  # rewritten inside the transaction the member's own write opens, so a
  # log that will not take an entry leaves the group holding what it
  # lent. The card row and the group row are two tables, and a client's
  # sync token counts on the entry that ties them.
  def test_a_propagated_edit_rolls_back_with_the_members_write
    Dir.mktmpdir do |dir|
      path = Pathname.new(dir) / "contacts.db"
      group = ProTacts::Store.connect(path) do |store|
        store.put("aiden", vcard(AIDEN))
        FixtureData.seed_group(store, members: ["aiden"], lines: [HOUSEHOLD_ADDRESS])
      end

      ProTacts::Store.connect(path) do |store|
        served = store.contact("aiden").vcard.to_s
        submitted = vcard(served.sub(RENDERED_ADDRESS, RENDERED_EDITED_ADDRESS))

        assert_raises(RuntimeError) { FailingLog.new(database(store)).put("aiden", submitted) }
        assert_equal [RENDERED_ADDRESS], lent_lines(store, group)
        assert_equal served, store.contact("aiden").vcard.to_s
      end
    end
  end

  ## What propagation refuses

  # The refusal the line shape forced is gone: an edit arriving under
  # an `item` group with its label beside it — the spelling Contacts
  # gives a type it cannot model — is an edit like any other, and the
  # label column carries it to the group
  # (docs/plans/2026-10-25-contacts-on-entities.md, "A group's address
  # carries a label like a card's").
  def test_an_edit_under_a_label_reaches_the_group
    labeled = ["item1.ADR:;;8 Calculus Close;London;England;NW1 1AB;United Kingdom", "item1.X-ABLabel:dom"]

    with_store({"aiden" => AIDEN}) do |store|
      group = FixtureData.seed_group(store, members: ["aiden"], lines: [HOUSEHOLD_ADDRESS])
      served = store.contact("aiden").vcard.to_s

      store.put("aiden", vcard(served.sub(RENDERED_ADDRESS, labeled.join("\r\n"))))

      assert_equal labeled, lent_lines(store, group)
      assert_equal AIDEN, card_row(store, "aiden").fetch(:vcard)
      assert_empty sentry_messages
    end
  end

  # One group's untouched line must not be attributed to another
  # group's lent line. A member of two groups that each lend an
  # address, editing one of them, submits one edited line and one
  # untouched: attributed in a single pass, whichever group came first
  # would take the other's line as its own edit and the other would
  # read a deletion.
  def test_a_lent_line_is_not_attributed_anothers_untouched_line
    with_store({"aiden" => AIDEN}) do |store|
      household = FixtureData.seed_group(store, members: ["aiden"], lines: [HOUSEHOLD_ADDRESS])
      other = FixtureData.seed_group(store, members: ["aiden"], lines: [OWN_ADDRESS])
      served = store.contact("aiden").vcard.to_s

      store.put("aiden", vcard(served.sub(RENDERED_ADDRESS, RENDERED_EDITED_ADDRESS)))

      assert_equal [RENDERED_EDITED_ADDRESS], lent_lines(store, household)
      assert_equal [OWN_ADDRESS], lent_lines(store, other)
      assert_equal AIDEN, card_row(store, "aiden").fetch(:vcard)
      assert_empty sentry_messages
    end
  end

  # Two addresses of the lent name, neither of them what it says: the
  # edit cannot be told from the addition, so both stay the member's
  # own — an edit is never lost — and the ambiguity is reported rather
  # than guessed at.
  def test_two_candidates_for_one_lent_line_are_stored_and_reported
    with_store({"aiden" => AIDEN}) do |store|
      group = FixtureData.seed_group(store, members: ["aiden"], lines: [HOUSEHOLD_ADDRESS])
      served = store.contact("aiden").vcard.to_s
      submitted = served.sub(RENDERED_ADDRESS, "#{RENDERED_EDITED_ADDRESS}\r\n#{OWN_ADDRESS}")

      store.put("aiden", vcard(submitted))

      assert_equal [RENDERED_ADDRESS], lent_lines(store, group)
      assert_equal AIDEN, card_row(store, "aiden").fetch(:vcard)
      assert_equal 2, store.contact("aiden").addresses.length
      assert_equal 1, sentry_messages.length
    end
  end

  # A member whose entity holds the address its group lends keeps one
  # copy of it: the untouched lent copy is struck before anything is
  # attributed, so the member's own component is what is left over and
  # only the group's copy goes back to it.
  def test_a_line_the_member_and_its_group_both_spell_keeps_one_copy
    with_store({"aiden" => AIDEN}) do |store|
      store.put("aiden", vcard(AIDEN.sub("END:VCARD\r\n", "#{HOUSEHOLD_ADDRESS}\r\nEND:VCARD\r\n")))
      group = FixtureData.seed_group(store, members: ["aiden"], lines: [HOUSEHOLD_ADDRESS])
      served = store.contact("aiden").vcard.to_s
      assert_equal 2, served.scan(RENDERED_ADDRESS).length

      store.put("aiden", vcard(served))

      assert_equal AIDEN, card_row(store, "aiden").fetch(:vcard)
      assert_equal [HOUSEHOLD], store.contact("aiden").addresses
      assert_equal [RENDERED_ADDRESS], lent_lines(store, group)
      assert_equal served, store.contact("aiden").vcard.to_s
    end
  end

  ## The migration

  # A database from before the diff column loses its log to 006, which
  # is what that migration trades for a column that is never null: an
  # entry written then has no diff and no way to be given one. The
  # sequence restarts with it, and the widened action vocabulary is
  # still there on the other side.
  def test_the_diff_migration_drops_the_change_log
    Dir.mktmpdir do |dir|
      path = Pathname.new(dir) / "contacts.db"
      Sequel.connect("sqlite://#{path}") do |db|
        Sequel::Migrator.run(db, ProTacts::Store::MIGRATIONS.to_s, target: 2)
        db[:changes].insert(card_id: "aiden", action: "put", etag: '"a1"')
        db[:changes].insert(card_id: "aiden", action: "delete", etag: nil)
      end

      ProTacts::Store.connect(path) do |store|
        assert_empty store.changes

        store.put("aiden", vcard(AIDEN))
        store.save_edit("aiden", vcard(AIDEN.sub("FN:Aiden", "FN:Aiden Smith")), birthday: nil, addresses: [], note: nil)
        change = store.changes.last
        assert_equal %w[aiden edit], [change.card_id, change.action]
        assert_equal 2, change.sequence
      end
    end
  end

  # The sort keys 015 writes are the ones a rebuild writes. A blank
  # family name reads as none, so the id stands in for it just as it
  # does for a card with no name at all.
  def test_the_sort_key_migration_agrees_with_a_rebuild
    Dir.mktmpdir do |dir|
      path = Pathname.new(dir) / "contacts.db"
      Sequel.connect("sqlite://#{path}") do |db|
        Sequel::Migrator.run(db, ProTacts::Store::MIGRATIONS.to_s, target: 14)
        db[:cards].insert(id: "jane", vcard: "BEGIN:VCARD\r\nVERSION:3.0\r\nN:;Jane;;;\r\nUID:jane\r\nEND:VCARD\r\n")
        db[:cards].insert(id: "nameless", vcard: "BEGIN:VCARD\r\nVERSION:3.0\r\nUID:nameless\r\nEND:VCARD\r\n")
      end

      ProTacts::Store.connect(path) do |store|
        sort_keys = -> { FixtureData.database(store)[:sort_keys].order(:card_id).select_map([:card_id, :sort_key]) }
        migrated = sort_keys.()
        store.rebuild_index

        assert_equal [["jane", "jane"], ["nameless", "nameless"]], migrated
        assert_equal migrated, sort_keys.()
      end
    end
  end

  # The group rebuild carries all three tables, and the hazard it is
  # written around is this one: dropping the old groups table with
  # foreign keys on runs an implicit DELETE FROM, and the members and
  # the lent lines would cascade away behind it. So the members and
  # the lent lines — components, since 018 — are asserted across the
  # upgrade, and both cascades asserted still to fire on the far side
  # — a rebuild that forgot to redeclare them would pass the first
  # half of this alone.
  def test_the_migration_carries_a_group_with_its_members_and_properties
    Dir.mktmpdir do |dir|
      path = Pathname.new(dir) / "contacts.db"
      Sequel.connect("sqlite://#{path}") do |db|
        Sequel::Migrator.run(db, ProTacts::Store::MIGRATIONS.to_s, target: 4)
        db[:cards].insert(id: "aiden", vcard: AIDEN)
        db[:groups].insert(id: "nous", name: "Booles")
        db[:group_properties].insert(group_id: "nous", position: 0, line: HOUSEHOLD_ADDRESS)
        db[:group_members].insert(group_id: "nous", card_id: "aiden")
      end

      ProTacts::Store.connect(path) do |store|
        contact = store.contact("aiden")
        assert_includes contact.vcard.to_s, RENDERED_ADDRESS
        nous = group_named(store, "Booles").id
        assert_equal nous, contact.served_addresses.fetch(0).lent_by&.id

        database(store)[:cards].where(id: "aiden").delete
        assert_empty database(store)[:group_members].all

        database(store)[:entities].where(id: nous).delete
        assert_empty database(store)[:addresses].all
        assert_empty database(store)[:notes].all
      end
    end
  end

  # The entities rebuild carries cards and every table under them, for
  # 005's hazard on a larger scale. Rows asserted across the upgrade,
  # and the cascade from an entity asserted to reach each of them — a
  # child redeclared without its foreign key would keep its row here.
  # A client's href gets an entity of its own; a minted one is kept.
  def test_the_migration_makes_each_card_an_entity_and_carries_its_rows
    minted = "kkkkllllmmmm"
    Dir.mktmpdir do |dir|
      path = Pathname.new(dir) / "contacts.db"
      Sequel.connect("sqlite://#{path}") do |db|
        Sequel::Migrator.run(db, ProTacts::Store::MIGRATIONS.to_s, target: 15)
        db[:cards].insert(id: "aiden", vcard: AIDEN, created_at: "2026-01-02T03:04:05.678Z")
        db[:cards].insert(id: minted, vcard: ZED.gsub("znorth", minted))
        db[:card_properties].insert(card_id: "aiden", position: 0, name: "FN", value: "Aiden")
        db[:card_parameters].insert(card_id: "aiden", position: 0, name: "TYPE", value: "HOME")
        db[:birthdays].insert(card_id: "aiden", year: 1985, month: 4, day: 12)
        db[:groups].insert(id: "nous", name: "Booles")
        db[:group_members].insert(group_id: "nous", card_id: "aiden")
        db[:search_keys].insert(card_id: "aiden", key: "{}")
        db[:sort_keys].insert(card_id: "aiden", sort_key: "aiden")
      end

      ProTacts::Store.connect(path) do |store|
        db = database(store)
        entity = card_row(store, "aiden").fetch(:entity_id)
        assert_match(/\A[k-z]{12}\z/, entity)
        assert_equal minted, card_row(store, minted).fetch(:entity_id)
        assert_equal "2026-01-02T03:04:05.678Z", card_row(store, "aiden").fetch(:created_at)
        assert_equal ProTacts::Birthday.new(year: 1985, month: 4, day: 12), store.contact("aiden").birthday
        assert_equal %w[aiden], group_named(store, "Booles").members
        tables = %i[card_properties card_parameters birthdays group_members search_keys sort_keys]
        tables.each { assert_equal 1, db[it].count, it }

        db[:entities].where(id: entity).delete
        tables.each { assert_empty db[it].all, it }
        assert_equal [minted], db[:cards].select_map(:id)
      end
    end
  end

  # 016's test again for the groups, which are re-minted on the way:
  # rows across the upgrade under the new id, the log moved with them —
  # a deleted group's tombstone too — and the cascade from a group's
  # entity reaching each table under it.
  def test_the_migration_makes_each_group_an_entity_and_carries_its_rows
    Dir.mktmpdir do |dir|
      path = Pathname.new(dir) / "contacts.db"
      Sequel.connect("sqlite://#{path}") do |db|
        Sequel::Migrator.run(db, ProTacts::Store::MIGRATIONS.to_s, target: 16)
        db[:entities].insert(id: "kkkkllllmmmm")
        db[:cards].insert(entity_id: "kkkkllllmmmm", id: "aiden", vcard: AIDEN)
        db[:groups].insert(id: "nous", name: "Booles")
        db[:group_properties].insert(group_id: "nous", position: 0, line: HOUSEHOLD_ADDRESS)
        db[:group_members].insert(group_id: "nous", card_id: "aiden")
        db[:group_photos].insert(group_id: "nous", bytes: Sequel.blob("photo"))
        db[:group_changes].insert(group_id: "nous", action: "create", detail: "{}")
        db[:group_changes].insert(group_id: "zzzz", action: "delete", detail: "{}")
      end

      ProTacts::Store.connect(path) do |store|
        db = database(store)
        nous = group_named(store, "Booles").id
        assert_match(/\A[k-z]{12}\z/, nous)
        assert_equal [HOUSEHOLD], store.group(nous).addresses
        assert_equal %w[aiden], store.group(nous).members
        assert_equal %w[create], store.group_changes_of(nous).map(&:action)
        moved = db[:group_changes].select_map(:group_id)
        assert_empty moved & %w[nous zzzz]
        assert moved.all? { it.match?(/\A[k-z]{12}\z/) }
        tables = %i[groups addresses group_members group_photos]
        tables.each { assert_equal 1, db[it].count, it }

        db[:entities].where(id: nous).delete
        tables.each { assert_empty db[it].all, it }
        assert_equal %w[aiden], db[:cards].select_map(:id)
      end
    end
  end

  # A database at the old shape — BDAY in the card, no birthdays table
  # — is carried over by the same subtraction a write makes: modeled
  # forms move, unmodeled forms stay put.
  def test_the_migration_moves_a_modeled_bday_out_of_the_cards
    shared = ZED.sub("UID:znorth", "UID:xavi").sub("END:VCARD\r\n", "BDAY:1985-04-12\rNOTE:b\r\nEND:VCARD\r\n")
    Dir.mktmpdir do |dir|
      path = Pathname.new(dir) / "contacts.db"
      Sequel.connect("sqlite://#{path}") do |db|
        Sequel::Migrator.run(db, ProTacts::Store::MIGRATIONS.to_s, target: 1)
        db[:cards].insert(id: "aiden", vcard: AIDEN_BORN)
        db[:cards].insert(id: "znorth", vcard: ZED.sub("END:VCARD\r\n", "BDAY:19850412\r\nEND:VCARD\r\n"))
        db[:cards].insert(id: "xavi", vcard: shared)
      end

      ProTacts::Store.connect(path) do |store|
        assert_equal AIDEN, card_row(store, "aiden").fetch(:vcard)
        assert_equal ProTacts::Birthday.new(year: 1985, month: 4, day: 12), birthday_row(store, "aiden")
        assert_equal AIDEN.sub("END:VCARD\r\n", "BDAY:1985-04-12\r\nEND:VCARD\r\n"), store.contact("aiden").vcard.to_s

        # Unmodeled: byte-identical, no birthday row beside it.
        assert_equal ZED.sub("END:VCARD\r\n", "BDAY:19850412\r\nEND:VCARD\r\n"), store.contact("znorth").vcard.to_s
        assert_nil birthday_row(store, "znorth")

        # A BDAY sharing its line's bytes stays put: the line moves as
        # one or not at all, where the first property alone would have
        # moved the birthday and dropped the NOTE unwitnessed.
        assert_equal shared, store.contact("xavi").vcard.to_s
        assert_nil birthday_row(store, "xavi")
      end
    end
  end

  # A database from before the one-note invariant is joined onto it:
  # a card's several NOTEs become one value, a group's several NOTE
  # rows become the one row a member's edit writes back to, and a
  # card holding one note all along keeps its bytes. The member
  # serves the group's joined note as one section, the shape every
  # write composes from here
  # (docs/plans/2026-09-25-one-note-per-contact.md).
  # The cards already stored are keyed as the table lands, so a search
  # finds them before any is written again.
  def test_the_migration_keys_the_cards_already_stored
    Dir.mktmpdir do |dir|
      path = Pathname.new(dir) / "contacts.db"
      Sequel.connect("sqlite://#{path}") do |db|
        Sequel::Migrator.run(db, ProTacts::Store::MIGRATIONS.to_s, target: 13)
        db[:cards].insert(id: "aiden", vcard: AIDEN)
        db[:cards].insert(id: "znorth", vcard: ZED)
      end

      ProTacts::Store.connect(path) do |store|
        assert_equal({"aiden" => ["aiden"], "znorth" => ["zed"]}, store.search_keys_by_recency.transform_values(&:names))
      end
    end
  end

  # An Apple address moves onto the entity whole: its `pref` and the
  # X-ABADR beside it ride on the row, no line is left behind in the
  # stored card, and the served card carries both again.
  def test_the_migration_carries_an_addresses_parameters_and_companions
    apple = AIDEN.sub(
      "END:VCARD\r\n",
      "item1.ADR;type=HOME;type=pref:;;7 Calculus Close;London;;;\r\nitem1.X-ABADR:gb\r\nEND:VCARD\r\n",
    )
    Dir.mktmpdir do |dir|
      path = Pathname.new(dir) / "contacts.db"
      Sequel.connect("sqlite://#{path}") do |db|
        Sequel::Migrator.run(db, ProTacts::Store::MIGRATIONS.to_s, target: 17)
        db[:entities].insert(id: "kkkkllllmmmm")
        db[:cards].insert(id: "aiden", vcard: apple, entity_id: "kkkkllllmmmm")
      end

      ProTacts::Store.connect(path) do |store|
        address = store.contact("aiden").addresses.fetch(0)

        assert_equal [[%w[type pref]], ["X-ABADR:gb"]], [address.parameters, address.companions]
        assert_equal AIDEN, card_row(store, "aiden").fetch(:vcard)
        assert_includes store.contact("aiden").vcard.to_s,
                        "item1.ADR;type=pref;TYPE=HOME:;;7 Calculus Close;London;;;\r\nitem1.X-ABADR:gb\r\n"
      end
    end
  end

  def test_the_migration_joins_several_notes_into_one
    two_notes = AIDEN.sub("END:VCARD\r\n", "NOTE:First.\r\nNOTE:Second.\r\nEND:VCARD\r\n")
    Dir.mktmpdir do |dir|
      path = Pathname.new(dir) / "contacts.db"
      Sequel.connect("sqlite://#{path}") do |db|
        Sequel::Migrator.run(db, ProTacts::Store::MIGRATIONS.to_s, target: 11)
        db[:cards].insert(id: "aiden", vcard: two_notes)
        db[:cards].insert(id: "znorth", vcard: ZED.sub("END:VCARD\r\n", "NOTE:One only.\r\nEND:VCARD\r\n"))
        db[:groups].insert(id: "nous", name: "Booles")
        db[:group_properties].insert(group_id: "nous", position: 0, line: HOUSEHOLD_ADDRESS)
        db[:group_properties].insert(group_id: "nous", position: 1, line: "NOTE:Gate code 1854.")
        db[:group_properties].insert(group_id: "nous", position: 2, line: "NOTE:Bins on Tuesday.")
        db[:group_members].insert(group_id: "nous", card_id: "znorth")
      end

      ProTacts::Store.connect(path) do |store|
        joined = AIDEN.sub("END:VCARD\r\n", "NOTE:First.\\n\\nSecond.\r\nEND:VCARD\r\n")
        assert_equal joined, store.contact("aiden").vcard.to_s
        assert_equal "First.\n\nSecond.", store.contact("aiden").note

        assert_equal(
          [HOUSEHOLD, "Gate code 1854.\n\nBins on Tuesday."],
          [group_named(store, "Booles").addresses.fetch(0), group_named(store, "Booles").note],
        )
        marker = store.contact("znorth").lent.fetch(0).marker_line
        served = ZED.sub(
          "END:VCARD\r\n",
          "#{RENDERED_ADDRESS}\r\nNOTE:One only.\\n\\nShared · Booles:\\nGate code 1854.\\n\\nBins on Tuesday.\r\n" \
          "#{marker}\r\nEND:VCARD\r\n",
        )
        assert_equal served, store.contact("znorth").vcard.to_s
      end
    end
  end

  # 018 changes what a client downloads for a card holding an address
  # or a note, or lent one, so each such card is logged at the etag
  # the store now serves — the ctag and a sync token's delta are the
  # log — and a card holding neither serves its bytes as before and is
  # not. Each card's history opens on the card as it served at 017,
  # spelled out here, so a history replaying to the card served now
  # shows the logged diff starts where the client was left.
  def test_the_component_migration_logs_each_card_whose_served_card_moved
    own = AIDEN.sub("UID:aiden", "ADR:;;1 Long Road;;;;\r\nUID:aiden")
    xavi = ZED.gsub("znorth", "xavi").sub("FN:Zed", "FN:Xavi")
    version = Digest::SHA256.hexdigest([HOUSEHOLD_ADDRESS, HOUSEHOLD_NOTE, "Booles"].join("\0"))
    stored = {"aiden" => own, "xavi" => xavi, "znorth" => ZED}
    served = stored.merge(
      "xavi" => xavi.sub(
        "END:VCARD\r\n",
        "#{HOUSEHOLD_ADDRESS}\r\nNOTE:Shared · Booles:\\nGate code 1854.\r\nX-PT-LENT:Booles:#{version}\r\nEND:VCARD\r\n",
      ),
    )
    Dir.mktmpdir do |dir|
      path = Pathname.new(dir) / "contacts.db"
      Sequel.connect("sqlite://#{path}") do |db|
        Sequel::Migrator.run(db, ProTacts::Store::MIGRATIONS.to_s, target: 17)
        stored.each.with_index do |(id, card), index|
          entity = %w[k l m].fetch(index) * 12
          db[:entities].insert(id: entity)
          db[:cards].insert(id:, vcard: card, entity_id: entity)
          db[:changes].insert(
            card_id: id,
            action: "put",
            etag: ProTacts::ContactDetails.etag_for(vcard(served.fetch(id))),
            diff: ProTacts::CardDiff.between(nil, vcard(served.fetch(id))).to_json,
          )
        end
        {"nnnnnnnnnnnn" => "Booles", "oooooooooooo" => "Bowls"}.each do |id, name|
          db[:entities].insert(id:)
          db[:groups].insert(id:, name:)
        end
        db[:group_properties].insert(group_id: "nnnnnnnnnnnn", position: 0, line: HOUSEHOLD_ADDRESS)
        db[:group_properties].insert(group_id: "nnnnnnnnnnnn", position: 1, line: HOUSEHOLD_NOTE)
        db[:group_members].insert(group_id: "nnnnnnnnnnnn", card_id: "xavi")
        # A group lending nothing, which moves no member's card.
        db[:group_members].insert(group_id: "oooooooooooo", card_id: "znorth")
      end

      ProTacts::Store.connect(path) do |store|
        logged = store.changes(after: 3)

        assert_equal %w[aiden xavi], logged.map(&:card_id)
        logged.each { assert_equal ["put", store.contact(it.card_id).etag], [it.action, it.etag] }
        assert_equal "5", store.ctag
        assert_equal store.changes_of("znorth").fetch(0).etag, store.contact("znorth").etag
        stored.each_key do |id|
          rebuilt = Hash.new(0)
          store.changes_of(id).reverse_each do |change|
            change.diff.removed.each { rebuilt[it] -= 1 }
            change.diff.added.each { rebuilt[it] += 1 }
          end
          lines = ProTacts::CardDiff.between(nil, store.contact(id).vcard).added
          assert_equal lines.tally, rebuilt.reject { |_, count| count.zero? }, id
        end
      end
    end
  end

  # The example above over generated books: whatever each card holds
  # of its own and whichever groups lend it what, a card whose served
  # card the move changes — one holding an address or a note above its
  # UID, where the composition will not put it back, or a member of a
  # group lending either — is logged once at the etag it now serves,
  # and any other card is not logged and serves the card stored at 017.
  # Each case builds on a copy of one database migrated to 017, the
  # change log test's own economy.
  def test_the_component_migration_logs_exactly_the_cards_it_moved
    ids = %w[ada bob cy]
    groups = {"nnnnnnnnnnnn" => "Booles", "oooooooooooo" => nil}
    Dir.mktmpdir do |dir|
      template = Pathname.new(dir) / "template.db"
      Sequel.connect("sqlite://#{template}") { Sequel::Migrator.run(it, ProTacts::Store::MIGRATIONS.to_s, target: 17) }
      runs = 0
      Hegel.test(test_cases: 50) do |tc|
        path = Pathname.new(dir) / "#{runs += 1}.db"
        FileUtils.cp(template, path)
        lends = groups.keys.to_h { [it, tc.draw(sets(sampled_from([HOUSEHOLD_ADDRESS, HOUSEHOLD_NOTE]))).to_a] }
        books = ids.to_h { |id|
          own = tc.draw(sets(sampled_from(["ADR:;;1 Long Road;;;;", "NOTE:Own note."]))).map { "#{it}\r\n" }
          card = "BEGIN:VCARD\r\nVERSION:3.0\r\nFN:#{id}\r\n#{own.join}UID:#{id}\r\nEND:VCARD\r\n"
          birthday = tc.draw(optional(just(ProTacts::Birthday.new(year: 1985, month: 4, day: 12))))
          [id, [card, birthday, tc.draw(sets(sampled_from(groups.keys))).to_a]]
        }
        Sequel.connect("sqlite://#{path}") do |db|
          groups.each do |id, name|
            db[:entities].insert(id:)
            db[:groups].insert(id:, name:)
            lends.fetch(id).each.with_index { |line, position| db[:group_properties].insert(group_id: id, position:, line:) }
          end
          books.each.with_index do |(id, (card, birthday, member_of)), index|
            entity = %w[k l m].fetch(index) * 12
            db[:entities].insert(id: entity)
            db[:cards].insert(id:, vcard: card, entity_id: entity)
            db[:birthdays].insert(card_id: id, **birthday.to_h) if birthday
            member_of.each { db[:group_members].insert(group_id: it, card_id: id) }
          end
        end
        moved = books.select { |_, (card, _, member_of)|
          card.match?(/^(ADR|NOTE):/) || member_of.any? { !lends.fetch(it).empty? }
        }.keys

        ProTacts::Store.connect(path) do |store|
          assert_equal moved, store.changes.map(&:card_id)
          store.changes.each { assert_equal store.contact(it.card_id).etag, it.etag }
          assert_equal moved.length.to_s, store.ctag
          (ids - moved).each do |id|
            card, birthday, = books.fetch(id)
            expected = birthday ? card.sub("END:VCARD\r\n", "#{birthday.to_line}\r\nEND:VCARD\r\n") : card
            assert_equal expected, store.contact(id).vcard.to_s
          end
        end
      end
    end
  end

  def test_a_snapshot_holds_the_stored_state
    with_store({"aiden" => AIDEN_BORN}) do |store|
      group = store.create_group(name: "Booles")
      store.add_member(group, "aiden")
      store.name_book("alpha@example.com", "Alpha Chen")

      snapshot = store.snapshot

      assert_equal({"aiden" => AIDEN}, snapshot.cards)
      assert_equal({"aiden" => ProTacts::Birthday.new(year: 1985, month: 4, day: 12)}, snapshot.birthdays)
      assert_equal [["Booles", ["aiden"]]], snapshot.groups.map { [it.name, it.members] }
      assert_equal({"alpha@example.com" => "Alpha Chen"}, snapshot.books)
    end
  end

  ## The change log, driven

  # Clients' writes and the admin's in any order, against the two
  # promises the change log makes (Store's class comment, and #put):
  # a client holding any token it was ever handed catches up to the
  # book by applying what #changes hands it, and a card's history,
  # its diffs replayed oldest first, rebuilds the card it ends in.
  class ChangeLogMachine < Hegel::StateMachine
    # A few ids, so writes land on cards that exist as often as not.
    IDS = %w[ada bob cy].freeze #: Array[String]

    def initialize(store, tc)
      @store = store
      # A token with the book its client held when it took it: the
      # first is a client that has never synced.
      @tokens = Hegel::Stateful::Pool.new(tc)
      @tokens.add([0, {}])
      # Each group's lines and how many `lines` entries its log held at
      # the last check, for the step that moves them to be measured by.
      @groups = {}
      # Every card exists from the start, so a group has members to
      # lend to within a step or two rather than only after the puts.
      IDS.each { @store.put(it, card(tc, it)) }
    end

    # A card a write might carry: any name, and a TEL or two that may
    # repeat, which a diff counts rather than sets. Any name but one
    # holding a NUL, which is not text a card can be made of
    # (VCard.text?).
    def card(tc, id)
      name = ProTacts::VCard.escape(tc.draw(text(max_size: 10, min_codepoint: 1)))
      phones = tc.draw(arrays(sampled_from(["TEL:+1 555 0100\r\n", "TEL:+1 555 0199\r\n"]), max_size: 3))
      ProTacts::VCard.new("BEGIN:VCARD\r\nVERSION:3.0\r\nFN:#{name}\r\n#{phones.join}UID:#{id}\r\nEND:VCARD\r\n")
    end

    # What a client downloading the whole book now would hold: each
    # card's etag, by id.
    def book = @store.contacts.to_h { [it.id, it.etag] }

    rule(:put) do |tc|
      id = tc.draw(sampled_from(IDS))
      @store.put(id, card(tc, id), client: tc.draw(booleans))
    end

    rule(:edit) do |tc|
      id = tc.draw(sampled_from(IDS))
      tc.assume(@store.contact(id))
      @store.save_edit(id, card(tc, id), birthday: nil, addresses: [], note: nil)
    end

    rule(:delete) do |tc|
      @store.delete(tc.draw(sampled_from(IDS)))
    end

    rule(:sync) do
      @tokens.add([@store.latest_sequence, book])
    end

    # A client's sync-collection report (RFC 6578 section 3.2): the
    # entries after its token, applied in order to what it held.
    rule(:catch_up) do |tc|
      sequence, held = tc.draw(@tokens.values_reusable)
      caught_up = @store.changes(after: sequence).each_with_object(held.dup) { |change, cards|
        if change.action == ProTacts::Store::Action::DELETE
          cards.delete(change.card_id)
        else
          cards[change.card_id] = change.etag
        end
      }
      raise "a client at #{sequence} caught up to #{caught_up}, not #{book}" unless caught_up == book
    end

    rule(:read_history) do |tc|
      id = tc.draw(sampled_from(IDS))
      rebuilt = Hash.new(0)
      @store.changes_of(id).reverse_each do |change|
        change.diff.removed.each { rebuilt[it] -= 1 }
        change.diff.added.each { rebuilt[it] += 1 }
      end
      lines = @store.contact(id)&.vcard&.lines&.map(&:content)&.reject(&:empty?) || []
      raise "#{id}'s history rebuilds #{rebuilt}, not #{lines}" unless rebuilt.reject { |_, count| count.zero? } == lines.tally
    end

    # The groups' writes, which move cards nobody wrote to: names that
    # collide, a book's among them, and components the member edits
    # below can find in a served card.
    GROUP_NAMES = [nil, "Booles", "Curies", "sync:Alpha Chen"].freeze #: Array[String?]
    ADDRESSES = [HOUSEHOLD, HOUSEHOLD.with(street: "9 Calculus Close", label: "work")].freeze #: Array[ProTacts::Contact::Address]
    NOTES = ["Gate code 1854.", "Gate code 1912."].freeze #: Array[String]

    # A member's edits to what its groups lend, as the substitution a
    # client makes in the served card: a street rewritten, an address
    # deleted, a note section rewritten or emptied.
    MEMBER_EDITS = [
      ["7 Calculus Close", "8 Calculus Close"],
      ["9 Calculus Close", "8 Calculus Close"],
      ["8 Calculus Close", "7 Calculus Close"],
      ["#{RENDERED_ADDRESS}\r\n", ""],
      ["Gate code 1854.", "Gate code 1912."],
      ["Gate code 1912.", ""],
    ].freeze #: Array[[String, String]]

    def a_group(tc)
      groups = @store.all_groups
      tc.assume(!groups.empty?)
      tc.draw(sampled_from(groups))
    end

    def a_card(tc)
      ids = @store.contact_ids
      tc.assume(!ids.empty?)
      tc.draw(sampled_from(ids))
    end

    # The names no group holds, and nameless, which any number may be.
    def free_names = (GROUP_NAMES - @store.all_groups.map(&:name)) | [nil]

    def set_components(tc, id)
      @store.set_group_components(
        id, tc.draw(arrays(sampled_from(ADDRESSES), max_size: 2)), tc.draw(optional(sampled_from(NOTES)))
      )
    end

    # Created with members and components, the admin's two saves in a
    # row, so a lending group is one step away rather than three. At
    # least one member where there is a card: an empty group is the
    # draw's favourite, and moves no card.
    rule(:create_group) do |tc|
      ids = @store.contact_ids
      members = ids.empty? ? [] : tc.draw(sets(sampled_from(ids), min_size: 1, max_size: 3)).to_a
      id = @store.create_group(name: tc.draw(sampled_from(free_names)), members:)
      set_components(tc, id)
    end

    # Any rename #rename_group takes: a book's group keeps its name,
    # and a name is one group's.
    rule(:rename_group) do |tc|
      group = a_group(tc)
      tc.assume(!group.sync?)
      @store.rename_group(group.id, name: tc.draw(sampled_from(free_names)))
    end

    rule(:set_group_components) do |tc|
      set_components(tc, a_group(tc).id)
    end

    rule(:join) do |tc|
      @store.add_member(a_group(tc).id, a_card(tc))
    end

    rule(:leave) do |tc|
      @store.remove_member(a_group(tc).id, a_card(tc))
    end

    rule(:delete_group) do |tc|
      group = a_group(tc)
      tc.assume(group.name != ProTacts::Group::EVERYONE)
      @store.delete_group(group.id)
    end

    # A member PUTs its served card back with one lent component
    # edited, the marker vouching for it, so the edit reaches the group.
    rule(:member_put) do |tc|
      members = @store.contacts.reject { it.lent.empty? }
      tc.assume(!members.empty?)
      member = tc.draw(sampled_from(members))
      served = member.vcard.to_s
      edits = MEMBER_EDITS.select { served.include?(it.first) }
      tc.assume(!edits.empty?)
      from, to = tc.draw(sampled_from(edits))
      @store.put(member.id, ProTacts::VCard.new(served.sub(from, to)))
    end

    invariant(:the_ctag_is_the_last_entry) do
      raise "the ctag is #{@store.ctag}" unless @store.ctag == (@store.changes.last&.sequence || 0).to_s
    end

    # The log never misses a served change: whatever wrote a card's
    # bytes, the card's last entry carries what it serves now.
    invariant(:every_card_serves_its_last_entry) do
      @store.contacts.each do |contact|
        logged = @store.changes_of(contact.id).first&.etag
        raise "#{contact.id} serves #{contact.etag}, but its last entry is #{logged}" unless logged == contact.etag
      end
    end

    # The group log's counterpart: a step that moved a group's lines
    # logged one `lines` entry for it, and a step that moved none
    # logged none (docs/plans/2026-09-23-group-change-log.md, "One
    # entry per primitive"). No rule writes one group's lines twice,
    # and a group made this step started from none.
    invariant(:a_group_logs_each_move_of_its_lines) do
      now = @store.all_groups.to_h { |group|
        logged = @store.group_changes_of(group.id).count { it.action == ProTacts::Store::GroupAction::LINES }
        [group.id, [group.composed_lines, logged]]
      }
      now.each do |id, (lines, logged)|
        was, was_logged = @groups.fetch(id, [[], 0])
        moved = was == lines ? 0 : 1
        raise "#{id}'s lines went #{was} to #{lines} over #{logged - was_logged} entries" unless logged - was_logged == moved
      end
      @groups = now
    end

    # And what the entries carry: a group's history, replayed oldest
    # first, rebuilds the name it goes by and the lines it lends —
    # #read_history's promise, in the group log's spelling.
    invariant(:a_groups_history_rebuilds_it) do
      @store.all_groups.each do |group|
        name = nil
        lines = Hash.new(0)
        @store.group_changes_of(group.id).reverse_each do |change|
          case change.action
          when ProTacts::Store::GroupAction::CREATE, ProTacts::Store::GroupAction::RENAME
            name = change.detail.fetch("name")
          when ProTacts::Store::GroupAction::LINES
            change.detail.fetch("removed").each { lines[it] -= 1 }
            change.detail.fetch("added").each { lines[it] += 1 }
          end
        end
        lines = lines.reject { |_, count| count.zero? }
        unless name == group.name && lines == group.composed_lines.tally
          raise "#{group.id}'s history rebuilds #{name.inspect} lending #{lines}, not #{group.name.inspect} lending #{group.composed_lines}"
        end
      end
    end
  end

  ## Address ids

  OTHER_ADDRESS = "ADR:;;2 Short Road;;;;" #: String

  def test_a_put_saying_the_same_addresses_keeps_their_ids
    two = AIDEN.sub("END:VCARD\r\n", "#{OWN_ADDRESS}\r\n#{OTHER_ADDRESS}\r\nEND:VCARD\r\n")

    with_store({"aiden" => two}) do |store|
      ids = address_ids(store, entity_of(store, "aiden"))

      store.put("aiden", vcard(store.contact("aiden").vcard.to_s))

      assert_equal 2, ids.length
      assert_equal ids, address_ids(store, entity_of(store, "aiden"))
    end
  end

  def test_a_reorder_moves_each_address_with_its_id
    other = HOUSEHOLD.with(street: "9 Calculus Close")

    with_store do |store|
      id = store.create_group(name: nil)
      store.set_group_components(id, [HOUSEHOLD, other], nil)
      ids = address_ids(store, id)

      store.set_group_components(id, [other, HOUSEHOLD], nil)

      assert_equal ids.reverse, address_ids(store, id)
    end
  end

  # One address left over on each side is that address edited, so a
  # move keeps the id the Christmas list names it by.
  def test_an_edit_of_one_address_keeps_its_id
    edited = OTHER_ADDRESS.sub("2 Short", "3 Short")

    with_store({"aiden" => AIDEN.sub("END:VCARD\r\n", "#{OWN_ADDRESS}\r\n#{OTHER_ADDRESS}\r\nEND:VCARD\r\n")}) do |store|
      ids = address_ids(store, entity_of(store, "aiden"))

      store.put("aiden", vcard(store.contact("aiden").vcard.to_s.sub(OTHER_ADDRESS, edited)))

      assert_equal ids, address_ids(store, entity_of(store, "aiden"))
      assert_equal "3 Short Road", store.contact("aiden").addresses.fetch(1).street
      assert_empty sentry_messages
    end
  end

  # Two edits at once could pair either way round, so neither keeps an
  # id rather than one taking the other's, and the loss is reported.
  def test_two_edits_at_once_are_new_addresses
    with_store({"aiden" => AIDEN.sub("END:VCARD\r\n", "#{OWN_ADDRESS}\r\n#{OTHER_ADDRESS}\r\nEND:VCARD\r\n")}) do |store|
      ids = address_ids(store, entity_of(store, "aiden"))
      served = store.contact("aiden").vcard.to_s

      store.put("aiden", vcard(served.sub("1 Long", "4 Long").sub("2 Short", "3 Short")))

      assert_empty address_ids(store, entity_of(store, "aiden")) & ids
      assert_equal ["a write dropped 2 address id(s) it could not pair with the addresses that replaced them"],
                   sentry_messages
    end
  end

  def test_a_deleted_addresses_id_is_never_handed_out_again
    other = HOUSEHOLD.with(street: "9 Calculus Close")
    third = HOUSEHOLD.with(street: "11 Calculus Close")

    with_store do |store|
      id = store.create_group(name: nil)
      store.set_group_components(id, [HOUSEHOLD, other], nil)
      kept, deleted = address_ids(store, id)

      store.set_group_components(id, [HOUSEHOLD], nil)
      store.set_group_components(id, [HOUSEHOLD, third], nil)

      ids = address_ids(store, id)
      assert_equal kept, ids.fetch(0)
      refute_includes ids, deleted
      assert_empty sentry_messages
    end
  end

  # The edit names its row by position (EditedContact::AddressEdit),
  # so the group's address keeps its id whatever else the PUT moved.
  def test_a_members_edit_of_a_lent_address_keeps_the_groups_id
    with_store({"aiden" => AIDEN}) do |store|
      id = FixtureData.seed_group(store, members: ["aiden"], lines: [HOUSEHOLD_ADDRESS])
      ids = address_ids(store, id)

      store.put("aiden", vcard(store.contact("aiden").vcard.to_s.sub(RENDERED_ADDRESS, RENDERED_EDITED_ADDRESS)))

      assert_equal ids, address_ids(store, id)
      assert_equal "8 Calculus Close", store.group(id).addresses.fetch(0).street
    end
  end

  def test_a_members_deletion_of_a_lent_address_leaves_the_others_ids
    other = "ADR;TYPE=work:;;9 Calculus Close;London;England;NW1 1AB;United Kingdom"

    with_store({"aiden" => AIDEN}) do |store|
      id = FixtureData.seed_group(store, members: ["aiden"], lines: [HOUSEHOLD_ADDRESS, other])
      _, kept = address_ids(store, id)

      store.put("aiden", vcard(store.contact("aiden").vcard.to_s.sub("#{RENDERED_ADDRESS}\r\n", "")))

      assert_equal [kept], address_ids(store, id)
    end
  end

  # Whatever two lists a write goes between, every address the two
  # share keeps a row that said what it says, at most one row is kept
  # for an address it did not say (the edit), and every other row is
  # newer than any the entity had. Drawn from a few addresses, so that
  # the lists share some and repeat some.
  def test_a_rewrite_keeps_an_id_only_for_the_address_it_named
    Dir.mktmpdir do |dir|
      template = Pathname.new(dir) / "template.db"
      ProTacts::Store.connect(template) {}
      runs = 0
      Hegel.test(test_cases: 50) do |tc|
        path = Pathname.new(dir) / "#{runs += 1}.db"
        FileUtils.cp(template, path)
        ProTacts::Store.connect(path) do |store|
          pool = tc.draw(arrays(read_addresses, min_size: 1, max_size: 3))
          before = tc.draw(arrays(sampled_from(pool), max_size: 4))
          after = tc.draw(arrays(sampled_from(pool), max_size: 4))
          id = store.create_group(name: nil)
          store.set_group_components(id, before, nil)
          old = address_ids(store, id).zip(before).to_h

          store.set_group_components(id, after, nil)

          ids = address_ids(store, id)
          assert_equal ids.uniq, ids
          assert_equal after, store.group(id).addresses
          rows = ids.zip(after)
          same, rest = rows.partition { |row, address| old[row]&.reads_as?(address) }
          edited, added = rest.partition { |row, _| old.key?(row) }
          left = before.dup
          shared = after.count { |address|
            index = left.index { it.reads_as?(address) }
            left.delete_at(index) if index
          }
          assert_equal shared, same.length
          assert_operator edited.length, :<=, 1
          added.each { |row, _| assert_operator row, :>, old.keys.max || 0 }
        end
      end
    end
  end

  # Each run starts from a copy of one migrated database rather than
  # migrating its own, which is most of what opening a store costs.
  def test_the_change_log_keeps_its_promises_whatever_the_writes
    Dir.mktmpdir do |dir|
      template = Pathname.new(dir) / "template.db"
      ProTacts::Store.connect(template) {}
      runs = 0
      Hegel.test(test_cases: 100, stateful_step_count: 20) do |tc|
        path = Pathname.new(dir) / "#{runs += 1}.db"
        FileUtils.cp(template, path)
        ProTacts::Store.connect(path) { |store| Hegel::Stateful.run(ChangeLogMachine.new(store, tc), tc) }
      end
    end
  end

  private

  # A store whose change-log write fails, after Store#put has already put
  # the card row in. Minitest 6 ships no stubbing, and a subclass says
  # what is being broken more plainly than a stub would.
  class FailingLog < ProTacts::Store
    private

    def record(card_id, action:, etag:, diff:)
      raise "the change log is unavailable"
    end
  end

  # The index is queried directly on purpose: it exists to be queried,
  # and a test that went back through the store would not show that it
  # can be.
  def database(store)
    store.instance_variable_get(:@database)
  end

  # A diff column's value, for a row inserted around the store.
  def diff_json(added: [], removed: [])
    ProTacts::CardDiff.new(added:, removed:).to_json
  end

  def card_row(store, id)
    database(store)[:cards].where(id:).sole
  end

  def entity_of(store, card_id) = card_row(store, card_id).fetch(:entity_id)

  def address_ids(store, entity_id)
    database(store)[:addresses].where(entity_id:).order(:position).select_map(:id)
  end

  # A group by its name, for a test whose group a migration re-minted.
  def group_named(store, name)
    store.all_groups.find { it.name == name } || raise("no group named #{name}")
  end

  def indexed_names(store, card_id)
    database(store)[:card_properties].where(card_id:).order(:position).select_map(:name)
  end

  def indexed_parameters(store, card_id, name)
    parameter = Sequel[:card_parameters]

    database(store)[:card_parameters]
      .join(:card_properties, [:card_id, :position])
      .where(parameter[:card_id] => card_id, Sequel[:card_properties][:name] => name)
      .order(parameter[:rowid])
      .select_map([parameter[:name], parameter[:value]])
  end

  def index_rows(store)
    [
      database(store)[:card_properties].order(:card_id, :position).all,
      database(store)[:card_parameters].order(:card_id, :position, :name, :value).all,
      database(store)[:search_keys].order(:card_id).all,
      database(store)[:sort_keys].order(:card_id).all,
    ]
  end

  # The birthday row read through the store's own model, so a test sees
  # the shape it holds and not the columns it came from.
  def birthday_row(store, id)
    birthday = database(store)[:birthdays].where(card_id: id).first
    birthday && ProTacts::Birthday.new(year: birthday[:year], month: birthday[:month], day: birthday[:day])
  end

  def wreck_the_index(store)
    database(store)[:card_parameters].delete
    database(store)[:card_properties].update(value: "wrong")
    database(store)[:search_keys].delete
    database(store)[:sort_keys].delete
  end
end
