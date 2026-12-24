import HTTPCore
import MailCore
import Policy

let now: Int64 = 1_800_000_000
let day: Int64 = 24 * 60 * 60
let work = try! AccountName("work")
let support = try! FolderName("Support")

func list(_ text: String, limits: AddressList.Limits = .init()) -> AddressList {
    ByteBuffer(bytes: text.utf8).withReadableSpan { AddressList(parsing: $0, limits: limits) }
}

/// One header field.
func field(_ text: String) -> AddressField { AddressField([list(text)]) }

let noField = AddressField([])

func mailboxes(_ addresses: [String]) -> [OutgoingMailbox] { addresses.map { try! OutgoingMailbox(address: $0) } }

func message(
    account: AccountName = work, folder: FolderName = support, from: String = "ann@example.com",
    to: String = "help@example.org", cc: String? = nil, received: Int64? = now - 60
) -> MessageFacts {
    MessageFacts(
        account: account, folder: folder, from: field(from), to: field(to), cc: cc.map(field) ?? noField,
        received: received)
}

func group(_ members: [AddressRule]) throws(RoleError) -> PeopleGroup {
    try PeopleGroup(name: "Boat Project", members: members)
}

let openSending = try! SendLimits(recipients: .anyone, repliesOnly: false, approval: .always)

/// A role with few limits, so that each test adds the one it is about.
func role(
    _ actions: Set<Action> = Set(Action.allCases), folders: Role.Folders = .any, people: Role.People = .anyone,
    age: Role.Age = .any, sending: SendLimits = openSending
) throws(RoleError) -> Role {
    try Role(
        name: "test", account: work, actions: actions, folders: folders, people: people, age: age,
        sending: actions.contains(.send) ? sending : nil)
}

extension Decision {
    var refusal: Refusal? { if case .refused(let refusal) = self { refusal } else { nil } }
}

extension SendDecision {
    var refusal: Refusal? { if case .refused(let refusal) = self { refusal } else { nil } }
}
