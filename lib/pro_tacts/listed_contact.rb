require "pro_tacts/contact"

module ProTacts
  # A contact as a list shows it: what a row, a sort, or a search reads
  # off one, built from the index (Store#listed_contacts) rather than
  # from the card's bytes. A list of contacts would otherwise parse
  # every card it draws, a picture's whole payload included, to show a
  # name beside an avatar.
  #
  # It holds the card's id and the index's Contact: one over the
  # indexed rows written back out with the PHOTO left out, and the
  # components the store holds. Its readings are that Contact's own, so
  # a row and the contact's page cannot disagree about a name, a phone,
  # or a label. That card is not the stored one: its bytes, its etag,
  # and its picture describe nothing a client is served, so this
  # answers none of them, and nothing that writes or guards a write
  # takes one. Whether there is a picture is read from the first bytes
  # the index holds of it (Contact.photo_head?).
  class ListedContact
    # @rbs @id: String
    # @rbs @contact: Contact
    # @rbs @photo: bool
    # @rbs @sort_key: String?

    #: (id: String, contact: Contact, photo: bool) -> void
    def initialize(id:, contact:, photo:)
      @id = id
      @contact = contact
      @photo = photo
    end

    attr_reader :id

    #: () -> String?
    def name = @contact.name

    #: () -> Array[String?]?
    def name_components = @contact.name_components

    #: () -> String?
    def nickname = @contact.nickname

    # A card with no name at all lists under its id: a list is where a
    # nameless card still needs a row.
    #: () -> String
    def name_label = @contact.name_label || id

    #: () -> String
    def initials
      letters = @contact.initials
      letters.empty? ? id[0].to_s.upcase : letters
    end

    # Kept, since a sort asks at every comparison; nothing writes
    # through a listed contact to change it.
    #: () -> String
    def sort_key
      @sort_key ||= @contact.sort_key.then { it.empty? ? id.downcase : it }
    end

    # Not Comparable, for Group#<=>'s reason.
    #: (ListedContact other) -> Integer?
    def <=>(other)
      [sort_key, id] <=> [other.sort_key, other.id]
    end

    #: () -> String?
    def organization = @contact.organization

    #: () -> bool
    def company? = @contact.company?

    #: () -> Birthday?
    def birthday = @contact.birthday

    #: () -> String?
    def birthday_label = @contact.birthday_label

    #: () -> Array[Contact::Phone]
    def phones = @contact.phones

    #: () -> Array[Contact::Email]
    def emails = @contact.emails

    #: () -> Array[Contact::Address]
    def served_addresses = @contact.served_addresses

    #: () -> String?
    def note = @contact.note

    #: () -> Array[Contact::Lent]
    def lent = @contact.lent

    #: () -> bool
    def photo? = @photo

    #: () -> String
    def inspect
      "#<#{self.class.name} id=#{id.inspect}#{" name=#{name.inspect}" if name}>"
    end
  end
end
