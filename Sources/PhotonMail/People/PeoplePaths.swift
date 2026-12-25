/// Where the pages for people are. They are below PhotonMail's own path, beside what agents use.
enum PeoplePaths {
    /// Below PhotonMail's path.
    static let part = "/people"
    /// With the path that `photonmail serve` uses.
    static let home = PhotonMail.Configuration().path + part
}
