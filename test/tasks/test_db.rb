require_relative "../test_helper"

require "open3"
require "pathname"
require "rake"
require "tmpdir"
require "yaml"

require "pro_tacts/store"
require "pro_tacts/vcard"

# Loaded once rather than per test: loading db.rake again redefines the
# class, and a redefinition is the warning noise this suite shed. The
# task it sits beside runs in the wiring test below.
load (Pathname.new(__dir__).parent.parent / "tasks" / "db.rake").to_s unless defined?(Db::Dump)

class DbTasksTest < Minitest::Test
  AIDEN = "BEGIN:VCARD\r\nVERSION:3.0\r\nFN:Aiden\r\nUID:aiden\r\nEND:VCARD\r\n"

  # The stored card as its bytes, and the three things beside it that no
  # card carries: the birthday, in a shape no client is sent, the group
  # with what it lends and who it lends to, and the name a login's book
  # goes by.
  def test_the_dump_writes_what_the_store_cannot_rebuild
    with_store do |store, root|
      store.put("aiden", vcard(AIDEN.sub("END:VCARD\r\n", "BDAY:1985-04\r\nEND:VCARD\r\n")))
      group = store.create_group(name: "Booles")
      store.set_group_components(group, [], "a household")
      store.add_member(group, "aiden")
      store.name_book("alpha@example.com", "Alpha Chen")

      dump(store, root)

      assert_equal AIDEN, (root / "dump" / "cards" / "aiden.vcf").binread
      assert_equal({"aiden" => {"year" => 1985, "month" => 4}}, YAML.safe_load((root / "dump" / "birthdays.yml").read))
      assert_equal(
        {"name" => "Booles", "addresses" => [], "note" => "a household", "members" => ["aiden"]},
        YAML.safe_load((root / "dump" / "groups" / "#{group}.yml").read)
      )
      assert_equal({"alpha@example.com" => "Alpha Chen"}, YAML.safe_load((root / "dump" / "books.yml").read))
    end
  end

  # A card's addresses and note are its entity's, not lines of its
  # bytes, so the dump writes them beside the cards, keyed by card id,
  # with whatever the address row carries beyond its reading.
  def test_the_dump_writes_a_cards_addresses_and_note
    with_store do |store, root|
      store.put("aiden", vcard(AIDEN.sub(
        "END:VCARD\r\n",
        "item1.ADR;type=HOME;type=pref:;;7 Calculus Close;London;;;\r\nitem1.X-ABADR:gb\r\nNOTE:Gate code 1854.\r\nEND:VCARD\r\n",
      )))
      store.put("bea", vcard(AIDEN.gsub("Aiden", "Bea").sub("UID:aiden", "UID:bea")))

      dump(store, root)

      assert_equal AIDEN, (root / "dump" / "cards" / "aiden.vcf").binread
      assert_equal(
        {"aiden" => [{"id" => address_ids(store).fetch(0),
                      "po_box" => "", "extended" => "", "street" => "7 Calculus Close", "locality" => "London",
                      "region" => "", "postal_code" => "", "country" => "", "label" => "home",
                      "parameters" => [%w[type pref]], "companions" => ["X-ABADR:gb"]}]},
        YAML.safe_load((root / "dump" / "addresses.yml").read)
      )
      assert_equal({"aiden" => "Gate code 1854."}, YAML.safe_load((root / "dump" / "notes.yml").read))
    end
  end

  # A group's addresses carry their ids too: a link can name a group's
  # address as well as a card's.
  def test_the_dump_writes_a_groups_addresses_with_their_ids
    address = ProTacts::Contact::Address.new(
      po_box: "", extended: "", street: "7 Calculus Close", locality: "London", region: "", postal_code: "",
      country: ""
    )

    with_store do |store, root|
      group = store.create_group(name: "Booles")
      store.set_group_components(group, [address, address.with(street: "9 Calculus Close")], nil)

      dump(store, root)

      dumped = YAML.safe_load((root / "dump" / "groups" / "#{group}.yml").read).fetch("addresses")
      assert_equal address_ids(store), dumped.map { it.fetch("id") }
      assert_equal ["7 Calculus Close", "9 Calculus Close"], dumped.map { it.fetch("street") }
    end
  end

  # A group's photo is beside its YAML, named by the type it sniffed
  # to, and leaves the dump when it leaves the store.
  def test_the_dump_writes_a_groups_photo_beside_it
    with_store do |store, root|
      group = store.create_group(name: "Booles")
      bytes = "\x89PNG\r\n\x1A\n\x00\xFF".b
      store.set_group_photo(group, ProTacts::Contact.photo_of(bytes))

      dump(store, root)
      assert_equal bytes, (root / "dump" / "groups" / "#{group}.png").binread

      store.remove_group_photo(group)
      dump(store, root)
      assert_equal ["#{group}.yml"], (root / "dump" / "groups").children.map { it.basename.to_s }
    end
  end

  # A deployment that has named no book still gets the file, so the
  # dump says there are none rather than leaving it to a missing file.
  def test_a_store_that_has_named_no_book_dumps_the_file_anyway
    with_store do |store, root|
      store.put("aiden", vcard(AIDEN))

      dump(store, root)

      assert_equal({}, YAML.safe_load((root / "dump" / "books.yml").read))
    end
  end

  # A dump over a dump matches the store: a card gone from it is gone
  # from the directory, and what the dump does not write is left alone.
  def test_a_dump_over_a_dump_drops_what_left_the_store
    with_store do |store, root|
      store.put("aiden", vcard(AIDEN))
      (root / "dump" / "cards").mkpath
      (root / "dump" / "cards" / "gone.vcf").write("stale")
      (root / "dump" / "README").write("mine")

      dump(store, root)

      assert_equal ["aiden.vcf"], (root / "dump" / "cards").children.map { it.basename.to_s }
      assert_equal "mine", (root / "dump" / "README").read
    end
  end

  # The dump is a repository of its own, so the snapshot a console
  # session starts from can be reverted to
  # (docs/plans/2026-09-20-the-dump-commits.md).
  def test_the_dump_commits_what_it_wrote
    with_store do |store, root|
      store.put("aiden", vcard(AIDEN))

      dump(store, root)

      assert_includes tracked(root / "dump"), "cards/aiden.vcf"
      assert_equal 1, subjects(root / "dump").size
      assert_match(/\Adump \d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ\z/, subjects(root / "dump").first)
    end
  end

  # History is the writes rather than the runs, so dumping again over an
  # unchanged store says nothing.
  def test_a_dump_that_moved_nothing_adds_no_commit
    with_store do |store, root|
      store.put("aiden", vcard(AIDEN))
      dump(store, root)

      dump(store, root)

      assert_equal 1, subjects(root / "dump").size
    end
  end

  # What left the store leaves the repository too, rather than staying
  # tracked at the revision it was deleted in.
  def test_the_commit_drops_what_left_the_store
    with_store do |store, root|
      store.put("aiden", vcard(AIDEN))
      dump(store, root)
      store.delete("aiden")

      dump(store, root)

      refute_includes tracked(root / "dump"), "cards/aiden.vcf"
    end
  end

  # The class above is the dump; this runs the task that wires it —
  # config and DUMP read at invoke, the store connected for it, the run
  # said on stdout.
  def test_the_task_dumps_the_data_directory
    with_store do |store, root|
      store.put("aiden", vcard(AIDEN))
      config = ProTacts.config
      overridden = ENV.delete("DUMP")

      ProTacts.config = ProTacts::Config.new("PRO_TACTS_DATA_DIR" => root.to_s)
      out, = capture_subprocess_io { Rake.application["db:dump"].invoke }

      assert_equal AIDEN, (root / "dump" / "cards" / "aiden.vcf").binread
      assert_match(/\Adumped .+ into .+\z/, out.lines(chomp: true).last)
    ensure
      ProTacts.config = config
      ENV["DUMP"] = overridden
    end
  end

  private

  def with_store
    Dir.mktmpdir do |root|
      root = Pathname.new(root)
      ProTacts::Store.connect(root / "contacts.db") { |store| yield store, root }
    end
  end

  def vcard(bytes) = ProTacts::VCard.new(bytes)

  # Read around the store, which hands out no id, so the test does not
  # take the dump's word for what the rows hold.
  def address_ids(store)
    store.instance_variable_get(:@database)[:addresses].order(:entity_id, :position).select_map(:id)
  end

  # The dump straight from the class it lives in; what varies per test
  # is exactly what the constructor takes.
  def dump(store, root)
    capture_subprocess_io { Db::Dump.new(store:, dump: root / "dump").call }
  end

  def tracked(dump) = git(dump, "ls-files")

  def subjects(dump) = git(dump, "log", "--format=%s")

  def git(dump, *arguments)
    out, error, status = Open3.capture3("git", "-C", dump.to_s, *arguments)
    raise error unless status.success?
    out.lines(chomp: true)
  end
end
