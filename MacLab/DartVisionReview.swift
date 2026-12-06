import Foundation
import Security
import CoreGraphics
import CoreText
import ImageIO
import UniformTypeIdentifiers

/// Optional second opinion. Never called without an explicitly configured key.
struct DartVisionReview {
    struct Choice {
        let id: String
        let description: String
    }

    private final class SessionCredential: @unchecked Sendable {
        let lock=NSLock()
        var value:String?
        func read()->String? { lock.withLock { value } }
        func set(_ newValue:String?) { lock.withLock { value=newValue } }
    }
    private static let sessionCredential=SessionCredential()
    static var configured: Bool { !key.isEmpty }
    private static var key: String {
        sessionCredential.read() ?? ProcessInfo.processInfo.environment["POSETRACK_DECISIONS_API_KEY"] ?? ""
    }
    static func acceptsKey(_ candidate:String)->Bool {
        let value=candidate.trimmingCharacters(in:.whitespacesAndNewlines)
        return value.range(of:#"^sk-[A-Za-z0-9_-]{12,250}$"#,options:.regularExpression) != nil
    }
    @discardableResult
    static func setSessionKey(_ input:String)->Bool {
        guard acceptsKey(input) else { return false }
        sessionCredential.set(input.trimmingCharacters(in:.whitespacesAndNewlines))
        return true
    }
    static func disableForSession() { sessionCredential.set("") }

    private struct Answer: Decodable {
        let name: String
        let type: String
        let choice: String?
        let confidence: Double?
    }
    private struct Reply: Decodable { let answers: [Answer] }

    enum Verdict: Equatable {
        case selected(String), abstained, lowConfidence, refused, malformed, network, http(Int), localInput
        var candidate:String? { if case .selected(let id)=self { return id };return nil }
        var status:String {
            switch self {
            case .selected: return "AIが候補を選択。"
            case .abstained: return "AIは候補を選びませんでした。"
            case .lowConfidence: return "AI候補の確信度が基準未満でした。"
            case .refused: return "AIは判定を返しませんでした。"
            case .malformed: return "APIの回答形式を確認できませんでした。"
            case .network: return "APIに接続できないか、時間切れです。"
            case .http(let code): return "APIが HTTP \(code) を返しました。"
            case .localInput: return "画像またはキーを確認できず、APIには送っていません。"
            }
        }
    }

    static func decodeVerdict(_ response: Data, ids: [String]) -> Verdict {
        guard let answers=try? JSONDecoder().decode(Reply.self,from:response).answers,
              answers.count==1, let a=answers.first, a.name=="candidate" else { return .malformed }
        if a.type=="refusal" { return .refused }
        guard a.type=="choice",let choice=a.choice else { return .malformed }
        if choice=="none" { return .abstained }
        guard ids.contains(choice),let confidence=a.confidence,confidence.isFinite,(0...1).contains(confidence) else { return .malformed }
        return confidence>=0.85 ? .selected(choice) : .lowConfidence
    }

    static func approvedChoice(_ response:Data,ids:[String])->String? {
        decodeVerdict(response,ids:ids).candidate
    }

    static func syntheticCheck() async -> String {
        guard let ctx=context(w:340,h:155) else { return Verdict.localInput.status }
        label("A      42",ctx:ctx,x:28,y:93,size:34)
        label("B      R1",ctx:ctx,x:28,y:25,size:34)
        guard let image=ctx.makeImage() else { return Verdict.localInput.status }
        let answer=await choose([.init(id:"row_a",description:"Top row marked A."),
                                 .init(id:"row_b",description:"Bottom row marked B.")],
              images:[image],instructions:"Which row shows the number 42 to the right of the label? If unclear choose none.")
        switch answer {
        case .selected("row_a"): return "実APIの画像確認に成功：合成画像の42を正しく選びました。"
        case .selected: return "実APIに接続済み。合成画像の選択が一致しませんでした。"
        default: return answer.status
        }
    }

    private final class FixedEndpoint: NSObject, URLSessionTaskDelegate, Sendable {
        func urlSession(_ session:URLSession,task:URLSessionTask,
                        willPerformHTTPRedirection response:HTTPURLResponse,
                        newRequest request:URLRequest,completionHandler:@escaping @Sendable (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    static func choose(_ choices:[Choice], images:[CGImage], instructions:String) async -> Verdict {
        let token=key
        guard !token.isEmpty, (1...4).contains(choices.count), Set(choices.map(\.id)).count==choices.count,
              (1...3).contains(images.count) else { return .localInput }
        var content:[[String:String]]=[["type":"input_text","text":instructions]]
        for image in images {
            guard let url=dataURL(image) else { return .localInput }
            content.append(["type":"input_image","image_url":url])
        }
        let options=choices.map { ["value":$0.id,"description":$0.description] } +
            [["value":"none","description":"Unclear, ambiguous, or none of the supplied candidates."]]
        let body:[String:Any]=["model":"gpt-6-luna","input":[["role":"user","content":content]],
                              "questions":[["name":"candidate","type":"choice","instructions":instructions,"choices":options]]]
        guard let data=try? JSONSerialization.data(withJSONObject:body),data.count<=3_000_000 else { return .localInput }
        var req=URLRequest(url:URL(string:"https://api.openai.com/v1/decisions")!)
        req.httpMethod="POST";req.httpBody=data
        req.setValue("Bearer "+token,forHTTPHeaderField:"Authorization")
        req.setValue("application/json",forHTTPHeaderField:"Content-Type")
        let config=URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest=6;config.timeoutIntervalForResource=8
        let session=URLSession(configuration:config,delegate:FixedEndpoint(),delegateQueue:nil)
        defer { session.finishTasksAndInvalidate() }
        do {
            let (bytes,response)=try await session.data(for:req)
            guard let code=(response as? HTTPURLResponse)?.statusCode else { return .network }
            guard code==200 else { return .http(code) }
            guard bytes.count<=256_000 else { return .malformed }
            return decodeVerdict(bytes,ids:choices.map(\.id))
        } catch { return .network }
    }

    private static func dataURL(_ img:CGImage)->String? {
        guard (1...900).contains(img.width),(1...900).contains(img.height) else { return nil }
        let bytes=NSMutableData()
        guard let target=CGImageDestinationCreateWithData(bytes,UTType.png.identifier as CFString,1,nil) else { return nil }
        CGImageDestinationAddImage(target,img,nil)
        guard CGImageDestinationFinalize(target),bytes.length<=1_200_000 else { return nil }
        return "data:image/png;base64,"+bytes.base64EncodedString()
    }

    /// Resize only inside the already-approved score crop; no new outside pixels can enter.
    static func scoreVariants(_ base: ScoreRegion) -> [ScoreRegion] {
        let r=base.rect
        return [base] + [CGRect(x:0,y:0.10,width:1,height:0.90),
                CGRect(x:0,y:0,width:1,height:0.90),
                CGRect(x:0.05,y:0.08,width:0.90,height:0.84)].compactMap { x in
            ScoreRegion(CGRect(x:r.minX+x.minX*r.width,y:r.minY+x.minY*r.height,
                width:x.width*r.width,height:x.height*r.height).intersection(r))
        }
    }

    static func scoreContactSheet(_ images:[CGImage])->CGImage? {
        guard (1...4).contains(images.count),
              let ctx=context(w:360,h:images.count*82) else { return nil }
        ctx.interpolationQuality = .high
        for (i,img) in images.enumerated() {
            let bottom=(images.count-i-1)*82
            label(String(UnicodeScalar(65+i)!),ctx:ctx,x:9,y:bottom+29)
            let scale=min(298.0/Double(img.width),70.0/Double(img.height))
            let w=Double(img.width)*scale,h=Double(img.height)*scale
            ctx.draw(img,in:CGRect(x:48,y:Double(bottom)+(82-h)/2,width:w,height:h))
        }
        return ctx.makeImage()
    }

    /// The crop from BoardFeed can contain room pixels: blank everything outside the board mask.
    static func boardImage(_ sample:ImpactSlice, cfg:LiveImpactConfig, points:[BoardPoint]=[])->CGImage? {
        guard cfg.board.count==cfg.w*cfg.h,sample.pixels.count==cfg.board.count*4,
              let ctx=context(w:cfg.w,h:cfg.h),let dst=ctx.data?.assumingMemoryBound(to:UInt8.self) else { return nil }
        for i in cfg.board.indices where cfg.board[i] {
            for c in 0..<3 { dst[4*i+c]=sample.pixels[4*i+c] }
        }
        for (i,p) in points.enumerated() {
            let x=(p.x*Double(cfg.width)-cfg.crop.minX)*Double(cfg.w)/cfg.crop.width
            let y=Double(cfg.h)-(p.y*Double(cfg.height)-cfg.crop.minY)*Double(cfg.h)/cfg.crop.height
            ctx.setStrokeColor(red:1,green:0.36,blue:0.06,alpha:1);ctx.setLineWidth(1.6)
            ctx.strokeEllipse(in:CGRect(x:x-4,y:y-4,width:8,height:8))
            label(String(UnicodeScalar(65+i)!),ctx:ctx,x:Int(x)+5,y:Int(y)+5)
        }
        return ctx.makeImage()
    }

    private static func context(w:Int,h:Int)->CGContext? {
        guard let c=CGContext(data:nil,width:w,height:h,bitsPerComponent:8,bytesPerRow:4*w,
                    space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        c.setFillColor(red:0,green:0,blue:0,alpha:1);c.fill(CGRect(x:0,y:0,width:w,height:h));return c
    }

    private static func label(_ value:String,ctx:CGContext,x:Int,y:Int,size:CGFloat=14) {
        let font=CTFontCreateWithName("Helvetica-Bold" as CFString,size,nil)
        let s=NSAttributedString(string:value,attributes:[
            .init(kCTFontAttributeName as String):font,
            .init(kCTForegroundColorAttributeName as String):CGColor(gray:1,alpha:1)])
        ctx.textMatrix = .identity;ctx.textPosition=CGPoint(x:x,y:y)
        CTLineDraw(CTLineCreateWithAttributedString(s),ctx)
    }
}


/// Review lifetime is independent of the recorder's stop and local-worker job IDs.
struct ImpactReviewLifetime {
    struct Ticket: Equatable {
        let run: UUID
        let event: UUID
    }
    enum Disposition: Equatable { case current, earlier, expired }
    private var run=UUID()
    private(set) var current:Ticket?
    mutating func startEvent()->Ticket {
        let ticket=Ticket(run:run,event:UUID())
        current=ticket
        return ticket
    }
    mutating func invalidate() { run=UUID();current=nil }
    func disposition(_ ticket:Ticket)->Disposition {
        guard ticket.run==run else { return .expired }
        return ticket==current ? .current : .earlier
    }
}


/// A single app-owned generic password, never a preference or a plain file.
struct DartVisionKeychain: @unchecked Sendable {
    enum Failure: Error { case status(OSStatus), invalidKey }
    var keychain: SecKeychain? = nil
    // The injectable location is used only by tests to isolate a disposable keychain.
    private var item: [String: Any] {
        [kSecClass as String:kSecClassGenericPassword,
         kSecAttrService as String:"net.posetrack.mac.threeview.decisions",
         kSecAttrAccount as String:"OpenAI project key"]
    }
    func read() throws -> String? {
        var request=item
        if let keychain { request[kSecMatchSearchList as String]=[keychain] }
        request[kSecMatchLimit as String]=kSecMatchLimitOne
        request[kSecReturnData as String]=true
        var data:CFTypeRef?
        let status=SecItemCopyMatching(request as CFDictionary,&data)
        if status==errSecItemNotFound { return nil }
        guard status==errSecSuccess else { throw Failure.status(status) }
        guard let data=data as? Data,let text=String(data:data,encoding:.utf8),
              DartVisionReview.acceptsKey(text) else { throw Failure.invalidKey }
        return text
    }
    func save(_ key:String) throws {
        guard DartVisionReview.acceptsKey(key) else { throw Failure.invalidKey }
        let data=Data(key.trimmingCharacters(in:.whitespacesAndNewlines).utf8)
        var request=item
        if let keychain { request[kSecUseKeychain as String]=keychain }
        request[kSecValueData as String]=data
        var status=SecItemAdd(request as CFDictionary,nil)
        if status==errSecDuplicateItem {
            var matching=item
            if let keychain { matching[kSecMatchSearchList as String]=[keychain] }
            status=SecItemUpdate(matching as CFDictionary,[kSecValueData as String:data] as CFDictionary)
        }
        guard status==errSecSuccess else { throw Failure.status(status) }
    }
    func remove() throws {
        var request=item
        if let keychain { request[kSecMatchSearchList as String]=[keychain] }
        let status=SecItemDelete(request as CFDictionary)
        guard status==errSecSuccess || status==errSecItemNotFound else { throw Failure.status(status) }
    }
}
