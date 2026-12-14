require "pro_tacts/contact"

module ProTacts
  # A contact in the book: a Contact with the id it is stored under —
  # the card's, the vCard's UID and the name in its href
  # (docs/plans/2026-01-12-carddav-architecture.md), what DAV hrefs and
  # the admin screens' URLs name. Everything a contact says is the
  # superclass's, and what falls back to the card's id is
  # ContactReadings::Identified's; what the subclass adds is the id,
  # which a contact the book does not hold cannot hand the screens that
  # link to one — the type checker keeps an import's preview out of
  # those screens (docs/plans/2026-10-25-contacts-on-entities.md, "The
  # types"). The name follows StoredAddress: the store's id beside what
  # the thing says.
  #
  # Only the store makes one: a StoredContact is a card the book holds,
  # composed with what its groups lend it. A card on its way in — an
  # import's preview, a submission being read back — is a Contact
  # until the store writes it.
  class StoredContact < Contact
    # @rbs @id: String

    include ContactReadings::Identified

    # Ids end up in paths and arrive from client-supplied hrefs, so an id
    # outside this charset cannot be served.
    ID_FORMAT = /\A[\w-]+\z/ #: Regexp

    # A contact from its id over what the store read for it.
    # Why `birthday:` and `inherited:` are required and carry no
    # default, and why the card is `stored:` rather than `vcard:`, is
    # docs/plans/2026-09-05-contact-takes-its-structure.md, "The
    # contracts".
    #
    # The id check is here rather than behind a factory: a guard a
    # caller can walk around by reaching for `new` is not a guard.
    #: (id: String, stored: VCard, birthday: Birthday?, inherited: Array[Contact::Inherited]) -> void
    def initialize(id:, stored:, birthday:, inherited:)
      raise ArgumentError, "invalid contact id: #{id}" unless id.match?(ID_FORMAT)

      @id = id
      super(stored:, birthday:, inherited:)
    end

    attr_reader :id

    # What a console session sees for one (console.rb): the default
    # would carry the stored card's whole bytes through @stored, which
    # makes a listing of contacts unreadable at a prompt.
    #: () -> String
    def inspect
      parts = ["id=#{id.inspect}"]
      parts << "name=#{name.inspect}" if name
      "#<#{self.class.name} #{parts.join(" ")}>"
    end
  end
end
