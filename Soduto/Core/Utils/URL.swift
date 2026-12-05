//
//  URL.swift
//  Soduto
//
//  Created by Giedrius Stanevičius on 2016-12-03.
//  Copyright © Soduto Soduto. All rights reserved.
//

import Foundation

public extension URL {
    
    /// Errors from turning an untrusted filename into a path.
    enum FileNameError: Error {
        /// The filename names no file once reduced to its last path component, such as "", ".", ".." or "/".
        case unsafe(String)
    }
    
    /// Reduces an untrusted filename, such as one sent by another device, to a single path component.
    /// Everything up to the last "/" is dropped, which turns "../../x" into "x", so a file can't land outside the folder it's saved in.
    /// ":" (shown as "/" in Finder) and "\" become "_", and surrounding whitespace is trimmed.
    /// Returns nil when what's left still doesn't name a file, such as "", ".", ".." or "/".
    static func sanitizedFileName(_ fileName: String) -> String? {
        let name = (fileName as NSString).lastPathComponent
            .replacingOccurrences(of: ":", with: "_")
            .replacingOccurrences(of: "\\", with: "_")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name != ".", name != "..", !name.contains("/") else { return nil }
        return name
    }
    
    /// Builds the destination in the Downloads folder for a file received from another device.
    /// Throws `FileNameError.unsafe` when `fileName` can't be reduced to a safe name.
    init(forDownloadedFile fileName: String) throws {
        guard let safeName = URL.sanitizedFileName(fileName) else {
            throw FileNameError.unsafe(fileName)
        }
        let dirUrl = try FileManager.default.url(for: .downloadsDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        self = dirUrl.appendingPathComponent(safeName, isDirectory: false)
    }
    
    func alternativeForDuplicate() -> URL {
        let pathExtension = self.pathExtension
        let urlWithoutExtension = !pathExtension.isEmpty ? self.deletingPathExtension() : self
        let pathWithoutExtension = urlWithoutExtension.path
        
        let updatedPathWithoutExtension: String
        let regex = try! NSRegularExpression(pattern: "(.*)[(](\\d+)[)]$")
        let range = NSMakeRange(0, pathWithoutExtension.count)
        if let match = regex.firstMatch(in: pathWithoutExtension, options: [], range: range){
            let prefix = substring(string: pathWithoutExtension, range: match.range(at: 1))
            let numberStr = substring(string: pathWithoutExtension, range: match.range(at: 2))
            let number = Int(numberStr) ?? 0
            updatedPathWithoutExtension = "\(prefix)(\(number + 1))"
        }
        else {
            updatedPathWithoutExtension = "\(urlWithoutExtension.path)(1)"
        }
        
        let updatedUrlWithoutExtension = URL(fileURLWithPath: updatedPathWithoutExtension)
        let updatedUrl = !pathExtension.isEmpty ? updatedUrlWithoutExtension.appendingPathExtension(pathExtension) : updatedUrlWithoutExtension
        return updatedUrl
    }
    
    
    // MARK: Private methods
    
    private func substring(string: String, range: NSRange) -> String {
        let startIndex = string.index(string.startIndex, offsetBy: range.location)
        let endIndex = string.index(startIndex, offsetBy: range.length)
        return String(string[startIndex ..< endIndex])
    }
}
