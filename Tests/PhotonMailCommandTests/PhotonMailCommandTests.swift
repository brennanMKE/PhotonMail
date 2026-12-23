import PhotonMail
import Testing
@testable import PhotonMailCommand

@Test func versionOptionPrintsTheVersion() {
    let result = PhotonMailCommand.respond(to: ["--version"])
    #expect(result.text == "photonmail \(PhotonMailVersion.current)")
    #expect(result.status == 0)
}

@Test(arguments: [[], ["--nope"], ["--version", "extra"]])
func otherArgumentsFail(arguments: [String]) {
    #expect(PhotonMailCommand.respond(to: arguments).status == 2)
}
