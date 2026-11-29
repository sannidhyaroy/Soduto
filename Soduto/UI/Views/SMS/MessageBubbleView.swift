//
//  MessageBubbleView.swift
//  Soduto
//
//  Created by Sannidhya Roy on 17/05/26.
//  Copyright © 2026 Soduto. All rights reserved.
//

import SwiftUI
import AppKit

/// Single message bubble. Right-aligned blue for outgoing, left-aligned gray for
/// incoming. Group MMS threads show the sender name above the bubble. URLs, phone
/// numbers, and email addresses inside the body are auto-detected and rendered as
/// clickable links. A small timestamp sits under each bubble on the bubble's side.
struct MessageBubbleView: View {
    let message: SMSService.Message
    let model: SMSDataModel
    /// Whether the parent thread has multiple participants; drives sender name display on incoming bubbles.
    let isGroupThread: Bool
    /// Whether the previous message in the visual order is from the same sender (within the same minute).
    /// When true, the bubble is rendered tighter: no sender name, no extra spacing.
    let isContinuation: Bool
    /// Whether this is the most recent message in the thread.
    /// Drives the initial `showTimestamp` state so the latest message always shows its time by default (Google Messages pattern: anchors the user in time).
    /// Still toggleable.
    let isLatestMessage: Bool
    
    /// Per-message timestamp visibility.
    /// Initial state mirrors `isLatestMessage`: visible by default for the most recent message, hidden for everything else.
    /// Tap on the bubble's row toggles it either way.
    @State private var showTimestamp: Bool
    
    init(message: SMSService.Message, model: SMSDataModel, isGroupThread: Bool, isContinuation: Bool, isLatestMessage: Bool) {
        self.message = message
        self.model = model
        self.isGroupThread = isGroupThread
        self.isContinuation = isContinuation
        self.isLatestMessage = isLatestMessage
        self._showTimestamp = State(initialValue: isLatestMessage)
    }
    
    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            if message.type.isFromMe {
                Spacer(minLength: 60)
                bubble
            } else {
                bubble
                Spacer(minLength: 60)
            }
        }
        .padding(.top, isContinuation ? 1 : 6)
        // Whole-row tap target: tapping anywhere alongside the bubble (in the spacer or the bubble's padding) toggles the timestamp
        // Text-area taps are handled inside `AutoSizingTextView` at the AppKit layer because `NSTextView` captures those clicks before SwiftUI sees them; both paths converge on `toggleTimestamp()`
        .contentShape(Rectangle())
        .onTapGesture {
            toggleTimestamp()
        }
    }
    
    @ViewBuilder
    private var bubble: some View {
        VStack(alignment: message.type.isFromMe ? .trailing : .leading, spacing: 2) {
            if !message.type.isFromMe && isGroupThread && !isContinuation {
                Text(model.displayName(for: message.addresses.first ?? ""))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 14)
            }
            
            // Inline attachment thumbnails
            // Tapping an image thumbnail requests the full file via `SMSService` and swaps in the downloaded image inline once it lands; there's no external viewer or default-app open yet
            // Non-image attachments render as a static chip with no download action yet
            if !message.attachments.isEmpty {
                ForEach(message.attachments) { att in
                    AttachmentThumbnailView(attachment: att, model: model)
                }
            }
            
            // Body: suppress entirely when empty AND we rendered an attachment above (no empty pill under the thumbnail)
            // Wrapped in `NSTextView` so links get pointing-hand cursor + native right-click "Open Link / Copy Link" menu; SwiftUI's Text doesn't expose either of those affordances on macOS
            // The bubble hugs short text because `LinkifiedTextView`'s sizeThatFits returns the actual used text width; the HStack's `Spacer(minLength: 60)` provides the implicit max width for wrapping long messages
            if !message.body.isEmpty {
                LinkifiedTextView(
                    attributedString: Self.attributedBody(
                        message.body,
                        isOutgoing: message.type.isFromMe
                    ),
                    isOutgoing: message.type.isFromMe,
                    onTelLinkClick: { [weak model] number in
                        model?.openOrStartThread(forPhoneNumber: number)
                    }
                )
                // `fixedSize(horizontal:)` makes SwiftUI use the `NSTextView`'s intrinsic width (capped at maxBubbleWidth via the layout manager) instead of proposing a width itself
                // Without this, the bubble fills its parent
                .fixedSize(horizontal: true, vertical: false)
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .background(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .fill(bubbleFill)
                )
            }
            
            // Inline timestamp under the bubble; hidden by default, revealed by tapping anywhere on the bubble.
            // Cluster headers cover the "where am I in time" case; the per-message timestamp is exact-time-on-demand
            if showTimestamp {
                Text(Self.timeFormatter.string(from: message.date))
                    .font(.system(size: 10))
                    .foregroundStyle(.tertiary)
                    .padding(.horizontal, 14)
                    .transition(.opacity)
            }
            
            if message.type == .failed {
                Text("Not delivered")
                    .font(.caption2)
                    .foregroundStyle(.red)
                    .padding(.horizontal, 14)
            }
        }
    }
    
    /// Toggle the per-message timestamp with the standard fade animation.
    /// Invoked from both AppKit (`AutoSizingTextView`'s mouseUp) and SwiftUI (`.onTapGesture` on padding).
    private func toggleTimestamp() {
        withAnimation(.easeInOut(duration: 0.18)) {
            showTimestamp.toggle()
        }
    }
    
    private var bubbleFill: AnyShapeStyle {
        if message.type.isFromMe {
            return AnyShapeStyle(Color.accentColor)
        } else {
            return AnyShapeStyle(Color.secondary.opacity(0.18))
        }
    }
    
    /// Build an `NSAttributedString` for the message body with detectable URLs, phone numbers, and email addresses turned into clickable links.
    /// Used by the `LinkifiedTextView` (`NSTextView` wrapper) which renders links with the proper macOS affordances (pointer cursor, right-click context menu).
    static func attributedBody(_ string: String, isOutgoing: Bool) -> NSAttributedString {
        let font = NSFont.systemFont(ofSize: 13)
        let baseColor: NSColor = isOutgoing ? .white : .controlTextColor
        let linkColor: NSColor = isOutgoing ? .white : .controlAccentColor
        
        let ns = NSMutableAttributedString(string: string, attributes: [
            .font: font,
            .foregroundColor: baseColor
        ])
        let types: NSTextCheckingResult.CheckingType = [.link, .phoneNumber]
        guard let detector = try? NSDataDetector(types: types.rawValue) else { return ns }
        let range = NSRange(location: 0, length: ns.length)
        for match in detector.matches(in: string, options: [], range: range) {
            var url: URL?
            if match.resultType == .link {
                url = match.url
            } else if match.resultType == .phoneNumber, let phone = match.phoneNumber {
                let stripped = phone.unicodeScalars
                    .filter { CharacterSet(charactersIn: "+0123456789").contains($0) }
                    .map { String($0) }.joined()
                if !stripped.isEmpty {
                    url = URL(string: "tel:\(stripped)")
                }
            }
            if let url {
                ns.addAttribute(.link, value: url, range: match.range)
                ns.addAttribute(.foregroundColor, value: linkColor, range: match.range)
                ns.addAttribute(.underlineStyle, value: NSUnderlineStyle.single.rawValue, range: match.range)
            }
        }
        return ns
    }
    
    /// Compact time-of-day format (24-hour by locale convention).
    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.timeStyle = .short
        f.dateStyle = .none
        return f
    }()
}

/// Renders the inline thumbnail for a single MMS attachment with a four-state UX:
/// - **Idle**: blurred preview + circular download-arrow overlay (tap to download)
/// - **Downloading**: blurred preview + spinner overlay
/// - **Downloaded**: crisp preview, no blur, no overlay, no further interaction (the in-app viewer was scrapped, this is the final view)
/// - **Failed**: blurred preview + retry-arrow overlay (tap to retry)
///
/// Non-image attachments (audio/video/unknown MIME) skip the blur since we don't have a raster preview for them; they render as a small static chip with no download action yet.
///
/// Decoded thumbnails are cached in a process-wide `NSCache` keyed by attachment identifier so scrolling doesn't re-decode the same images repeatedly.
private struct AttachmentThumbnailView: View {
    let attachment: SMSService.MessageAttachment
    @ObservedObject var model: SMSDataModel
    
    var body: some View {
        if isImageAttachment {
            imageContent
        } else {
            nonImageChip
        }
    }
    
    // MARK: State
    
    private var downloadState: SMSService.AttachmentDownloadState? {
        model.attachmentStates[attachment.uniqueIdentifier]
    }
    
    private var isDownloading: Bool {
        if case .downloading = downloadState { return true }
        return false
    }
    
    private var downloadedURL: URL? {
        if case .downloaded(let url) = downloadState { return url }
        return nil
    }
    
    private var didFail: Bool {
        if case .failed = downloadState { return true }
        return false
    }
    
    private var isImageAttachment: Bool {
        attachment.mimeType.hasPrefix("image/")
    }
    
    // MARK: Image content
    //
    // Idle       → blurred base64 preview + download button (tap to download)
    // Downloading→ blurred base64 preview + spinner
    // Downloaded → full-resolution image loaded from the cached file (no interaction yet but an the in-app viewer is desirable)
    // Failed     → blurred base64 preview + retry button (tap to retry)
    
    @ViewBuilder
    private var imageContent: some View {
        if let url = downloadedURL, let fullImage = Self.loadFullImage(url) {
            // Final crisp render; purely display, no interactive overlay
            Image(nsImage: fullImage)
                .resizable()
                .aspectRatio(contentMode: .fit)
                .frame(maxWidth: 280, maxHeight: 280)
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5)
                )
        } else if let preview = decodedImage {
            // Blurred base64 thumbnail with download / spinner / retry overlay
            Image(nsImage: preview)
                .resizable()
                .aspectRatio(contentMode: .fit)
                .frame(maxWidth: 220, maxHeight: 220)
                .blur(radius: 10)
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5)
                )
                .overlay(badgeOverlay)
                .overlay(
                    // Disabled while downloading so a double-tap doesn't queue duplicates
                    // Tap action covers both first-download AND retry-after-failure
                    ClickCatcher(isEnabled: !isDownloading, action: requestDownloadIfNeeded)
                )
                .animation(.easeInOut(duration: 0.2), value: downloadState)
        } else {
            // No base64 thumbnail at all (rare); fall back to the chip representation
            nonImageChip
        }
    }
    
    @ViewBuilder
    private var badgeOverlay: some View {
        if isDownloading {
            badgeBackground { SoftSpinner(diameter: 22, lineWidth: 2.5, color: .white) }
        } else if didFail {
            // Distinguishing retry-after-failure from first-download: red tint + a refresh-arrow glyph instead of the plain down arrow
            badgeBackground(tint: Color.red.opacity(0.65)) {
                Image(systemName: "arrow.clockwise")
                    .font(.system(size: 18, weight: .bold))
                    .foregroundStyle(.white)
            }
        } else {
            badgeBackground {
                Image(systemName: "arrow.down")
                    .font(.system(size: 18, weight: .bold))
                    .foregroundStyle(.white)
            }
        }
    }
    
    @ViewBuilder
    private func badgeBackground<Content: View>(
        tint: Color = Color.black.opacity(0.55),
        @ViewBuilder content: () -> Content
    ) -> some View {
        ZStack {
            Circle().fill(tint)
            content()
        }
        .frame(width: 48, height: 48)
        .overlay(Circle().strokeBorder(Color.white.opacity(0.18), lineWidth: 0.5))
        .shadow(color: .black.opacity(0.25), radius: 4, x: 0, y: 1)
    }
    
    @ViewBuilder
    private var nonImageChip: some View {
        HStack(spacing: 6) {
            if isDownloading {
                SoftSpinner(diameter: 12, lineWidth: 1.6, color: .secondary)
            } else {
                Image(systemName: attachmentSymbol)
            }
            Text(attachment.mimeType)
                .font(.caption2)
        }
        .foregroundStyle(.secondary)
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color.secondary.opacity(0.18))
        )
    }
    
    /// Fires `requestAttachment` for first-download AND retry-after-failure.
    /// Already-downloaded files don't re-trigger (we just show the crisp image).
    private func requestDownloadIfNeeded() {
        guard !isDownloading else { return }
        guard downloadedURL == nil else { return }
        model.smsService.requestAttachment(
            partId: attachment.partId,
            uniqueIdentifier: attachment.uniqueIdentifier,
            mimeType: attachment.mimeType,
            device: model.device
        )
    }
    
    /// Lazily decode the full-resolution image from the cache file.
    /// Process-wide `NSCache` keyed by URL string keeps repeated reads (scroll, re-render) cheap.
    private static let fullImageCache: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.totalCostLimit = 100 * 1024 * 1024
        cache.countLimit = 64
        return cache
    }()
    
    private static func loadFullImage(_ url: URL) -> NSImage? {
        let key = url.path as NSString
        if let cached = fullImageCache.object(forKey: key) { return cached }
        guard let img = NSImage(contentsOf: url) else { return nil }
        // Use 1 MB as a coarse "cost" since `NSImage.size` isn't a great memory proxy
        fullImageCache.setObject(img, forKey: key, cost: 1024 * 1024)
        return img
    }
    
    private var decodedImage: NSImage? {
        let key = "\(attachment.partId)|\(attachment.uniqueIdentifier)" as NSString
        if let cached = Self.thumbnailCache.object(forKey: key) {
            return cached
        }
        guard let b64 = attachment.encodedThumbnail else { return nil }
        guard attachment.mimeType.hasPrefix("image/") else { return nil }
        guard let data = Data(base64Encoded: b64, options: .ignoreUnknownCharacters) else { return nil }
        guard let img = NSImage(data: data) else { return nil }
        Self.thumbnailCache.setObject(img, forKey: key, cost: data.count)
        return img
    }
    
    private var attachmentSymbol: String {
        if attachment.mimeType.hasPrefix("audio/") { return "waveform" }
        if attachment.mimeType.hasPrefix("video/") { return "play.rectangle" }
        if attachment.mimeType.hasPrefix("image/") { return "photo" }
        return "paperclip"
    }
    
    /// Bounded by total byte cost; eviction kicks in around 50 MB across the process.
    /// Re-decoded thumbnails are cheap, so missing the cache isn't catastrophic.
    private static let thumbnailCache: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.totalCostLimit = 50 * 1024 * 1024
        cache.countLimit = 256
        return cache
    }()
}

// MARK: - LinkifiedTextView

/// A thin `NSTextView` wrapper that renders an `NSAttributedString` with proper macOS link affordances: pointing-hand cursor over `.link` spans, native right-click context menu ("Open Link", "Copy Link"), single-click opens the URL.
/// Text outside links is selectable for normal copy/paste.
/// SwiftUI's `Text` doesn't expose any of these, so we delegate body rendering to AppKit for message bubbles that may contain URLs / phone numbers / emails.
private struct LinkifiedTextView: NSViewRepresentable {
    let attributedString: NSAttributedString
    let isOutgoing: Bool
    /// Called when the user clicks (or selects "Send Message" from the right-click menu) on a `tel:` link inside the body.
    /// The plain phone number is passed (no `tel:` prefix).
    /// Non-`tel:` links fall through to NSTextView's default handling, which hands `http(s)://` and `mailto:` URLs to `NSWorkspace.open`.
    let onTelLinkClick: (String) -> Void
    /// Hard cap on the bubble's text width.
    /// The text container is sized to this in `intrinsicContentSize` so short text reports a hugging width and long text wraps at the cap, both reliably, without depending on SwiftUI's flaky `sizeThatFits`.
    var maxBubbleWidth: CGFloat = 360
    
    func makeNSView(context: Context) -> AutoSizingTextView {
        let textView = AutoSizingTextView()
        textView.isEditable = false
        textView.isSelectable = true
        textView.drawsBackground = false
        textView.textContainerInset = .zero
        textView.textContainer?.lineFragmentPadding = 0
        // `widthTracksTextView = false` so the cap we set inside `intrinsicContentSize` sticks during layout instead of being overwritten by the view's frame width
        textView.textContainer?.widthTracksTextView = false
        textView.textContainer?.heightTracksTextView = false
        textView.delegate = context.coordinator
        textView.onTelLinkClick = onTelLinkClick
        textView.maxBubbleWidth = maxBubbleWidth
        // Seed text storage here so SwiftUI's first `intrinsicContentSize` query has real content to measure
        // Without this, the initial layout pass measures empty text → 0 width → bubble settles at the parent's proposed width (full row) before `updateNSView` fills the storage
        textView.textStorage?.setAttributedString(attributedString)
        return textView
    }
    
    func updateNSView(_ nsView: AutoSizingTextView, context: Context) {
        // Override NSTextView's default link styling per-bubble
        // Without this, links render in the system accent (blue) regardless of the colour we baked into the NSAttributedString; that produced blue-on-blue links inside outgoing (accent-coloured) bubbles, killing contrast
        nsView.linkTextAttributes = [
            .foregroundColor: isOutgoing ? NSColor.white : NSColor.controlAccentColor,
            .underlineStyle: NSUnderlineStyle.single.rawValue,
            .cursor: NSCursor.pointingHand
        ]
        nsView.onTelLinkClick = onTelLinkClick
        nsView.maxBubbleWidth = maxBubbleWidth
        // Cheap guard against re-replacing identical text (would clear any in-progress mouse selection mid-drag)
        if nsView.textStorage?.string != attributedString.string {
            nsView.textStorage?.setAttributedString(attributedString)
        }
        nsView.invalidateIntrinsicContentSize()
    }
    
    func makeCoordinator() -> Coordinator { Coordinator() }
    
    final class Coordinator: NSObject, NSTextViewDelegate {
        /// Intercept every link click so we can:
        /// • Route `tel:` and `sms:` to the model (open the thread in-app instead of FaceTime or Messages, which can't send through the phone)
        /// • Refuse `file:` links, since a text message has no legitimate reason to open a file or app on this Mac
        /// • Refuse network links such as `smb:` or `vnc:`, which connect this Mac to another computer and can send it the user's name or password
        /// • Ask before opening any other link, showing the full URL, its website and the app it opens in (phishing defence: `https://apple.com@evil.example` really goes to `evil.example`, and app links can act as soon as they open)
        ///
        /// Returning `true` always suppresses `NSTextView`'s default `NSWorkspace.open`; we open ourselves when the user confirms.
        func textView(_ textView: NSTextView, clickedOnLink link: Any, at charIndex: Int) -> Bool {
            guard let url = (link as? URL) ?? (link as? String).flatMap(URL.init(string:)) else {
                return true
            }
            switch url.scheme?.lowercased() {
            case "tel", "sms":
                (textView as? AutoSizingTextView)?.onTelLinkClick?(Self.phoneNumber(from: url))
                return true
            case "file":
                Self.refuseLink(url, title: "Soduto doesn't open file links from messages", reason: "This link points to a file or app on your Mac, and a text message has no legitimate reason to open one.", in: textView.window)
                return true
            case let scheme? where Self.networkSchemes.contains(scheme):
                Self.refuseLink(url, title: "Soduto doesn't open network links from messages", reason: "This link connects your Mac to another computer and can send it your user name or password. If you trust the sender, copy the link and open it yourself.", in: textView.window)
                return true
            default:
                Self.confirmAndOpen(url, in: textView.window)
                return true
            }
        }
        
        /// Schemes that connect this Mac to another computer: file shares, screen sharing and remote shells.
        private static let networkSchemes: Set<String> = ["smb", "cifs", "afp", "nfs", "ftp", "ftps", "sftp", "vnc", "ssh", "telnet"]
        
        /// The phone number in a `tel:` or `sms:` link, without the scheme or any parameters such as `&body=` or `;ext=`.
        private static func phoneNumber(from url: URL) -> String {
            let raw = url.absoluteString
            let afterScheme = raw[(raw.range(of: ":")?.upperBound ?? raw.startIndex)...].drop(while: { $0 == "/" })
            let number = afterScheme.prefix(while: { !"?&;".contains($0) })
            return String(number).removingPercentEncoding ?? String(number)
        }
        
        /// Tells the user a link from a message won't be opened, with the reason, and offers to copy it.
        private static func refuseLink(_ url: URL, title: String, reason: String, in window: NSWindow?) {
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = title
            alert.informativeText = "\(reason)\n\n\(Self.truncatedMiddle(url.absoluteString, maxLength: 80))"
            alert.addButton(withTitle: "OK")
            alert.addButton(withTitle: "Copy Link")
            Self.present(alert, in: window) { response in
                guard response == .alertSecondButtonReturn else { return }
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(url.absoluteString, forType: .string)
            }
        }
        
        /// Shows `alert` as a sheet on the message window when there is one, otherwise app-modal.
        private static func present(_ alert: NSAlert, in window: NSWindow?, completion: @escaping (NSApplication.ModalResponse) -> Void) {
            if let window {
                alert.beginSheetModal(for: window, completionHandler: completion)
            } else {
                completion(alert.runModal())
            }
        }
        
        /// Modal confirmation before opening a URL in the app that handles it.
        /// Shows the full URL, its website for web links, and the app it opens in, so users can spot lookalike domains and unexpected apps before they commit.
        /// The alert is sheet-attached to the message window when possible so it doesn't steal focus from the rest of the app.
        private static func confirmAndOpen(_ url: URL, in window: NSWindow?) {
            // Show the URL, truncating in the middle for very long ones so both the scheme/host (left) and the path/query (right) stay visible; both are useful for spotting suspicious URLs
            // An unbroken URL string has no spaces for NSAlert to wrap on, so a long one can force the alert very wide and push the security-relevant host out of the immediately visible area
            let displayUrl = Self.truncatedMiddle(url.absoluteString, maxLength: 80)
            let alert = NSAlert()
            alert.alertStyle = .informational
            guard let appUrl = NSWorkspace.shared.urlForApplication(toOpen: url) else {
                alert.messageText = "No app can open this link"
                alert.informativeText = displayUrl
                alert.addButton(withTitle: "OK")
                Self.present(alert, in: window) { _ in }
                return
            }
            let appName = FileManager.default.displayName(atPath: appUrl.path)
            alert.messageText = "Open this link?"
            var details = "Soduto will open the following link in \(appName):\n\n\(displayUrl)"
            // The website is what the link really opens, which tricks like `https://apple.com@evil.example` or lookalike punycode hosts hide in the full URL
            if ["http", "https"].contains(url.scheme?.lowercased() ?? ""), let host = url.host {
                details += "\n\nWebsite: \(host)"
            }
            alert.informativeText = details
            alert.addButton(withTitle: "Open Link")
            alert.addButton(withTitle: "Cancel")
            // Make Cancel the safe default; pressing Enter does NOT open the link
            alert.buttons.first?.keyEquivalent = ""
            alert.buttons.last?.keyEquivalent = "\r"
            
            Self.present(alert, in: window) { response in
                if response == .alertFirstButtonReturn {
                    NSWorkspace.shared.open(url)
                }
            }
        }
        
        /// Middle-truncates `string` to `maxLength`, keeping a prefix and suffix around an ellipsis.
        /// Used so long URLs keep both their scheme/host and path/query visible instead of being cut off at one end.
        private static func truncatedMiddle(_ string: String, maxLength: Int) -> String {
            guard string.count > maxLength else { return string }
            let keep = (maxLength - 1) / 2
            let prefix = string.prefix(keep)
            let suffix = string.suffix(maxLength - keep - 1)
            return "\(prefix)…\(suffix)"
        }
    }
    
    // Note: deliberately no `sizeThatFits` override
    // SwiftUI's lazy layout in `LazyVStack` skips `sizeThatFits` calls unpredictably, which caused the recurring "bubble fills full width" bug
    // We now drive sizing entirely through AppKit's `intrinsicContentSize` (see AutoSizingTextView), combined with `fixedSize` on the SwiftUI side; both are documented, deterministic, and respected in lazy contexts
}

/// NSTextView subclass that reports its laid-out text bounds (both width AND height) as its intrinsic content size.
/// Combined with `.fixedSize(horizontal: true, vertical: false)` on the SwiftUI side, this makes the bubble hug short text and wrap long text at `maxBubbleWidth` reliably, across lazy SwiftUI layout passes.
///
/// Tap-to-toggle the per-message timestamp is handled by SwiftUI on the bubble's outer HStack (catches taps on the row's spacer + the bubble's padding).
/// Clicks that land on the text itself are eaten by NSTextView for text-selection / first-responder / link handling; we accept that trade-off for v1 in exchange for keeping the native right-click menu (Look up / Translate / Services / Share / Speech) intact.
private final class AutoSizingTextView: NSTextView {
    /// Forwarded to `LinkifiedTextView.onTelLinkClick`.
    /// Used by both the delegate's link-click interception and the right-click "Send Message" menu item.
    var onTelLinkClick: ((String) -> Void)?
    
    /// Hard cap on the text container width.
    /// `intrinsicContentSize` writes this into the layout manager before measuring so the reported width reflects the actually-used space (with wrapping kicking in at the cap).
    var maxBubbleWidth: CGFloat = 360
    
    override var intrinsicContentSize: NSSize {
        guard let layoutManager = layoutManager,
              let textContainer = textContainer else {
            return super.intrinsicContentSize
        }
        // Pin the container to the cap so the layout manager wraps long text at `maxBubbleWidth`, but reports the actual occupied width for short text via `usedRect`
        // Single pass; adding a second pass that snapped the container to `used.width` caused the bubble to lock at `maxBubbleWidth` on subsequent layout queries (layout manager + SwiftUI's `fixedSize` re-entry produced a feedback loop where used.width converged on `container.width`)
        textContainer.containerSize = NSSize(width: maxBubbleWidth, height: .greatestFiniteMagnitude)
        layoutManager.ensureLayout(for: textContainer)
        let used = layoutManager.usedRect(for: textContainer)
        return NSSize(width: ceil(used.width), height: ceil(used.height))
    }
    
    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        // Width changed → text rewraps → height may change → tell AutoLayout
        invalidateIntrinsicContentSize()
    }
    
    /// Replace the default link menu entirely when right-clicking on a `tel:` link.
    /// The stock "Open Link" / "Copy Link" items both route through `clickedOnLink:` (which we intercept), so they'd both end up sending a message, confusing.
    /// We build a fresh menu with three explicit actions:
    ///   • Send Message: open the thread in the Messages window (in-app)
    ///   • Call Number: call via FaceTime (the old "Open Link" behaviour, but clear)
    ///   • Copy Number: copy the bare number to the clipboard (no `tel:` prefix)
    ///
    /// The full text-selection menu (Look up, Translate, Services, etc.) is unaffected: that menu only appears outside link ranges.
    override func menu(for event: NSEvent) -> NSMenu? {
        guard let baseMenu = super.menu(for: event) else { return nil }
        guard let number = telNumber(at: event) else { return baseMenu }
        
        let menu = NSMenu()
        
        let sendItem = NSMenuItem(
            title: "Send Message",
            action: #selector(sendMessageFromContextMenu(_:)),
            keyEquivalent: ""
        )
        sendItem.target = self
        sendItem.representedObject = number
        menu.addItem(sendItem)
        
        let callItem = NSMenuItem(
            title: "Call Number",
            action: #selector(callNumberFromContextMenu(_:)),
            keyEquivalent: ""
        )
        callItem.target = self
        callItem.representedObject = number
        menu.addItem(callItem)
        
        let copyItem = NSMenuItem(
            title: "Copy Number",
            action: #selector(copyNumberFromContextMenu(_:)),
            keyEquivalent: ""
        )
        copyItem.target = self
        copyItem.representedObject = number
        menu.addItem(copyItem)
        
        return menu
    }
    
    @objc private func sendMessageFromContextMenu(_ sender: NSMenuItem) {
        guard let number = sender.representedObject as? String else { return }
        onTelLinkClick?(number)
    }
    
    @objc private func callNumberFromContextMenu(_ sender: NSMenuItem) {
        guard let number = sender.representedObject as? String,
              let url = URL(string: "tel:\(number)") else { return }
        NSWorkspace.shared.open(url)
    }
    
    @objc private func copyNumberFromContextMenu(_ sender: NSMenuItem) {
        guard let number = sender.representedObject as? String else { return }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(number, forType: .string)
    }
    
    /// Returns the bare phone number string if `event` lands on a `tel:` link, else `nil`.
    /// Note: triggers a benign QoS-inversion runtime warning ("user-interactive thread waiting on default-QoS thread") because `NSLayoutManager` / `NSTextStorage` take internal locks held by lower-priority redraw work.
    /// Attempted to pre-compute link rects in `makeNSView` / `updateNSView` to avoid this, but layout isn't valid yet in those callbacks (intrinsicContentSize is what installs the correct container width), so the pre-computation broke both link hit-testing and bubble width.
    /// Accepted as noise for now as the menu still appears in <1 ms.
    private func telNumber(at event: NSEvent) -> String? {
        guard let lm = layoutManager,
              let tc = textContainer,
              let storage = textStorage,
              storage.length > 0 else { return nil }
        let pt = convert(event.locationInWindow, from: nil)
        let adjusted = NSPoint(x: pt.x - textContainerOrigin.x,
                               y: pt.y - textContainerOrigin.y)
        let glyphIdx = lm.glyphIndex(for: adjusted, in: tc, fractionOfDistanceThroughGlyph: nil)
        guard glyphIdx < lm.numberOfGlyphs else { return nil }
        let charIdx = lm.characterIndexForGlyph(at: glyphIdx)
        guard charIdx < storage.length else { return nil }
        guard let url = storage.attribute(.link, at: charIdx, effectiveRange: nil) as? URL,
              url.scheme?.lowercased() == "tel" else { return nil }
        let raw = url.absoluteString
        let prefixEnd = raw.range(of: ":")?.upperBound ?? raw.startIndex
        let bare = String(raw[prefixEnd...]).removingPercentEncoding ?? String(raw[prefixEnd...])
        return bare.isEmpty ? nil : bare
    }
    
    /// Keep the bubble from stealing keyboard focus when the user clicks it for selection.
    override var acceptsFirstResponder: Bool { true }
    override var canBecomeKeyView: Bool { false }
}

// MARK: - ClickCatcher

/// Thin overlay NSView that handles `mouseDown` directly in AppKit.
/// Used to bypass SwiftUI's lazy hit-test machinery for clickable images inside a `LazyVStack`: those hit-test regions go stale after a `NavigationSplitView` sidebar toggle and don't recover until the user scrolls.
/// The `NSView`'s hit testing always works because it's part of AppKit's regular view hierarchy.
private struct ClickCatcher: NSViewRepresentable {
    var isEnabled: Bool = true
    let action: () -> Void
    
    func makeNSView(context: Context) -> ClickCatcherNSView {
        let view = ClickCatcherNSView()
        view.action = action
        view.isEnabled = isEnabled
        return view
    }
    
    func updateNSView(_ view: ClickCatcherNSView, context: Context) {
        view.action = action
        view.isEnabled = isEnabled
    }
    
    final class ClickCatcherNSView: NSView {
        var action: (() -> Void)?
        var isEnabled: Bool = true
        
        override var acceptsFirstResponder: Bool { false }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        
        override func mouseDown(with event: NSEvent) {
            guard isEnabled else { return }
            action?()
        }
    }
}

