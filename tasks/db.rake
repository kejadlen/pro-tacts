# A readable copy of what the store cannot rebuild: each stored card as
# its bytes, the birthdays, addresses, and notes beside the cards, the
# groups and their photos, and the books, split the way the store splits
# them
# (docs/plans/2026-09-12-database-dump.md,
# docs/plans/2026-09-19-books-in-the-dump.md,
# docs/plans/2026-10-12-group-photos.md). cards/ and groups/ are made
# to hold exactly what the store holds, so a dump kept in version
# control shows deletions too; anything else in the directory is left
# alone.
#
# The dump then commits what it wrote, into a repository of its own
# beside the code's — `data/` is ignored here — so a snapshot can be
# reverted to rather than overwritten by the next one
# (docs/plans/2026-09-20-the-dump-commits.md). This is the one place
# the tooling runs git; the app still runs none.

require "open3"
require "pathname"
require "pro_tacts"
require "yaml"

module Db
  class Dump
    def initialize(store:, dump:)
      @store = store
      @dump = dump
    end

    def call
      snapshot = @store.snapshot

      dump_directory(cards, snapshot.cards.to_h { |id, card| ["#{id}.vcf", card] })

      birthdays = snapshot.birthdays.sort_by { |id, _| id }.to_h { |id, birthday|
        [id, {"year" => birthday.year, "month" => birthday.month, "day" => birthday.day}.compact]
      }
      dump_file(@dump / "birthdays.yml", YAML.dump(birthdays))

      # The components a card's entity holds, keyed by card id like the
      # birthdays: the stored bytes carry none of them
      # (docs/plans/2026-10-25-contacts-on-entities.md).
      addresses = snapshot.addresses.sort_by { |id, _| id }.to_h { |id, rows| [id, rows.map { address_fields(it) }] }
      dump_file(@dump / "addresses.yml", YAML.dump(addresses))
      dump_file(@dump / "notes.yml", YAML.dump(snapshot.notes.sort_by { |id, _| id }.to_h))

      # A photo beside its group's YAML, named by the type its bytes
      # sniffed to, so the dump opens as the picture it is. The
      # components as the group holds them, not the lines a card
      # composes — the dump holds what the store cannot rebuild. The
      # addresses are the snapshot's, which carry their ids, rather than
      # the Group's, which carry none.
      photos = snapshot.group_photos.to_h { |id, photo| ["#{id}.#{photo.mime_type.delete_prefix("image/")}", photo.bytes] }
      dump_directory(groups, snapshot.groups.to_h { |group|
        ["#{group.id}.yml", YAML.dump({
          "name" => group.name,
          "addresses" => snapshot.group_addresses.fetch(group.id, []).map { address_fields(it) },
          "note" => group.note,
          "members" => group.members,
        }.compact)]
      }.merge(photos))

      dump_file(@dump / "books.yml", YAML.dump(snapshot.books))

      commit
    end

    private

    def cards = @dump / "cards"

    def groups = @dump / "groups"

    # An address as the dump writes it, a card's and a group's alike:
    # what the row holds, id first, leaving out a label, parameters, or
    # companions it has none of. The id is what a link to the address
    # names (docs/plans/2026-12-05-address-ids.md), so a dump without
    # it could not put a link back.
    def address_fields(stored)
      address = stored.address
      {"id" => stored.id,
       "po_box" => address.po_box, "extended" => address.extended, "street" => address.street,
       "locality" => address.locality, "region" => address.region, "postal_code" => address.postal_code,
       "country" => address.country, "label" => address.label,
       "parameters" => address.parameters, "companions" => address.companions}
        .reject { |_, value| value.nil? || value == [] }
    end

    # A directory holding exactly these files, so what left the store
    # leaves the dump.
    def dump_directory(directory, files)
      directory.mkpath
      directory.children.each { it.delete unless files.key?(it.basename.to_s) }
      files.each { |name, content| dump_file(directory / name, content) }
    end

    # Unchanged files are not rewritten, so a dump over a dump touches
    # only what moved. Compared as bytes: a card is UTF-8 and a file
    # read back is binary.
    def dump_file(path, content)
      path.binwrite(content) unless path.exist? && path.binread == content.b
    end

    # The repository is the dump's own, made on the first dump. The
    # identity is passed per invocation rather than read from the
    # machine's git configuration, so a host that dumps needs none set
    # up (docs/plans/2026-09-20-the-dump-commits.md).
    def commit
      git "init", "-b", "main" unless (@dump / ".git").exist?
      git "add", "--all"

      # Porcelain is the whole answer: empty means nothing to commit,
      # so a dump that moved nothing adds no commit and the history is
      # the writes rather than the runs. A failure here raises rather
      # than leaving a caller believing the snapshot was recorded.
      staged, error, = Open3.capture3("git", "-C", @dump.to_s, "status", "--porcelain")
      raise error unless error.empty?
      return if staged.empty?

      # The time is all a snapshot has to say for itself; what moved is
      # the store's change log, which the dump deliberately leaves out.
      git "-c", "user.name=pro-tacts", "-c", "user.email=dump@localhost",
          "-c", "commit.gpgsign=false",
          "commit", "--message", "dump #{Time.now.utc.strftime("%Y-%m-%dT%H:%M:%SZ")}"
    end

    # Rake's sh is out of reach here — its DSL lives on main, not on
    # Object — and a git command that fails must fail the dump.
    def git(*arguments)
      system("git", "-C", @dump.to_s, *arguments, exception: true)
    end
  end
end

namespace :db do
  desc "Dump the cards, their addresses and notes, birthdays, groups, and books into the data directory's dump/ and commit them there (DUMP=path to move it)"
  task :dump do
    require "pro_tacts/store"

    dump = Pathname.new(ENV.fetch("DUMP") { (ProTacts.config.data_dir / "dump").to_s })
    database = ProTacts.config.database_path
    ProTacts::Store.connect(database) do |store|
      Db::Dump.new(store:, dump:).call
    end
    puts "dumped #{database} into #{dump}"
  end
end
