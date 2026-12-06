import CryptoKit
import Foundation

@main
struct LabTrustSmoke {
    static func main() throws {
        let nonce=UUID(), otherNonce=UUID()
        let mac=Curve25519.KeyAgreement.PrivateKey(), phone=Curve25519.KeyAgreement.PrivateKey()
        let phonePublic=phone.publicKey.rawRepresentation, macPublic=mac.publicKey.rawRepresentation
        let code="012345ABCDEF", names=["synthetic-mac","synthetic-phone"]
        let macKey=try LabTrust.derive(mac,phonePublic,code:code,scope:"iphone",nonce:nonce)
        let phoneKey=try LabTrust.derive(phone,macPublic,code:code,scope:"iphone",nonce:nonce)
        let ipadKey=try LabTrust.derive(mac,phonePublic,code:code,scope:"ipad",nonce:nonce)
        let newSessionKey=try LabTrust.derive(mac,phonePublic,code:code,scope:"iphone",nonce:otherNonce)
        precondition(macKey==phoneKey && macKey.count==64 && macKey != ipadKey && macKey != newSessionKey)

        func proof(_ key:String, _ label:String="mac", _ scope:String="iphone", _ id:UUID?=nil,
                   _ identities:[String]?=nil, _ remote:Data?=nil) -> String {
            LabTrust.proof(secret:key,label:label,scope:scope,nonce:id ?? nonce,names:identities ?? names,
                           mobile:phonePublic,mac:remote ?? macPublic)
        }
        let expected=proof(macKey)
        precondition(LabTrust.matches(proof(phoneKey),expected))
        precondition(!LabTrust.matches(proof(ipadKey),expected))
        precondition(!LabTrust.matches(proof(macKey,"mobile"),expected))
        precondition(!LabTrust.matches(proof(macKey,"mac","ipad"),expected))
        precondition(!LabTrust.matches(proof(macKey,"mac","iphone",otherNonce),expected))
        precondition(!LabTrust.matches(proof(macKey,"mac","iphone",nonce,["other-mac","synthetic-phone"]),expected))
        precondition(!LabTrust.matches(proof(macKey,"mac","iphone",nonce,names,phonePublic),expected))
        precondition(!LabTrust.matches(nil,expected))
        let wrongCode=try LabTrust.derive(phone,macPublic,code:"FFFFFFFFFFFF",scope:"iphone",nonce:nonce)
        precondition(wrongCode != macKey)
        print("Trusted pairing: derived key agreement, device role, peer identity, session, direction and key substitution passed")
        if CommandLine.arguments.contains("--keychain") {
            let account="synthetic-test." + UUID().uuidString
            defer { _ = LabTrust.forget(account) }
            precondition(LabTrust.read(account)==nil)
            guard LabTrust.save(macKey,account:account) else {
                FileHandle.standardError.write(Data("Synthetic Keychain write unavailable in this session\n".utf8))
                exit(2)
            }
            precondition(LabTrust.read(account)==macKey)
            precondition(LabTrust.save(ipadKey,account:account))
            precondition(LabTrust.read(account)==ipadKey)
            precondition(LabTrust.forget(account) && LabTrust.read(account)==nil)
            print("Keychain: create, read, update and delete passed")
        }
    }
}
