import Foundation
import Security

@main struct KeychainSmoke {
    static func main() throws {
        let args=CommandLine.arguments
        precondition(args.count==3)
        let path=args[2], pass=Array("disposable-local-test-credential".utf8)
        let dummyFirst="sk-proj-FAKE_FIRST_123456789"
        let dummySecond="sk-proj-FAKE_SECOND_123456789"
        var ref:SecKeychain?
        let mode=args[1]
        if mode=="seed" {
            let result=path.withCString { name in
                pass.withUnsafeBytes { bytes in SecKeychainCreate(name,UInt32(bytes.count),bytes.baseAddress,false,nil,&ref) }
            }
            guard result==errSecSuccess else { throw DartVisionKeychain.Failure.status(result) }
        } else {
            let opened=path.withCString { SecKeychainOpen($0,&ref) }
            guard opened==errSecSuccess,let ref else { throw DartVisionKeychain.Failure.status(opened) }
            defer { _=SecKeychainDelete(ref) }
            let unlocked=pass.withUnsafeBytes { SecKeychainUnlock(ref,UInt32($0.count),$0.baseAddress,true) }
            guard unlocked==errSecSuccess else { throw DartVisionKeychain.Failure.status(unlocked) }
            let store=DartVisionKeychain(keychain:ref)
            let persisted=try store.read()
            guard persisted==dummyFirst else { throw DartVisionKeychain.Failure.invalidKey }
            print("original key verified after restart");fflush(stdout)
            if mode=="read-only" { return }
            try store.save(dummySecond)
            print("key update verified");fflush(stdout)
            let rotated=try store.read()
            guard rotated==dummySecond else { throw DartVisionKeychain.Failure.invalidKey }
            try store.remove()
            let removed=try store.read()
            guard removed==nil else { throw DartVisionKeychain.Failure.invalidKey }
            print("key restored in second process; replace and remove passed")
            return
        }
        guard let ref else { throw DartVisionKeychain.Failure.invalidKey }
        let store=DartVisionKeychain(keychain:ref)
        try store.save(dummyFirst)
        print("dummy key written to isolated test keychain")
    }
}
