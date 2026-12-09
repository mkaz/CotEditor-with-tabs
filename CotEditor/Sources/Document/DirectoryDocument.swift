//
//  DirectoryDocument.swift
//
//  CotEditor
//  https://coteditor.com
//
//  Created by 1024jp on 2024-05-01.
//
//  ---------------------------------------------------------------------------
//
//  © 2024-2026 1024jp
//
//  Licensed under the Apache License, Version 2.0 (the "License");
//  you may not use this file except in compliance with the License.
//  You may obtain a copy of the License at
//
//  https://www.apache.org/licenses/LICENSE-2.0
//
//  Unless required by applicable law or agreed to in writing, software
//  distributed under the License is distributed on an "AS IS" BASIS,
//  WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
//  See the License for the specific language governing permissions and
//  limitations under the License.
//

import AppKit
import UniformTypeIdentifiers
import Defaults
import DocumentFile
import SyntaxFormat
import URLUtils

final class DirectoryDocument: NSDocument {
    
    private enum SerializationKey {
        
        static let currentDocument = "currentDocument"
        static let openDocuments = "openDocuments"
    }
    
    
    // MARK: Public Properties
    
    /// Whether opening a file from the folder sidebar should create a new native tab by default.
    static var prefersOpeningInTab: Bool {
        
        DocumentWindow.userTabbingPreference != .manual
    }
    
    private(set) var fileNode: FileNode?
    private(set) weak var currentDocument: DataDocument?
    var documentHistory = DocumentHistory()
    
    /// The shared folder find model for all tabs of this directory document.
    var folderFinder: FolderFinder {
        
        if let cachedFolderFinder {
            return cachedFolderFinder
        }
        let finder = FolderFinder(document: self)
        self.cachedFolderFinder = finder
        return finder
    }
    
    /// The window controllers owned by this directory document.
    var directoryWindowControllers: [DocumentWindowController] {
        
        self.windowControllers.compactMap { $0 as? DocumentWindowController }
    }
    
    /// The file URLs currently displayed in all open tabs of this directory document.
    var tabFileURLs: [URL] {
        
        self.directoryWindowControllers.compactMap { $0.fileDocument?.fileURL }
    }
    
    
    // MARK: Private Properties
    
    private var documents: [DataDocument] = []
    private weak var lastActiveWindowController: DocumentWindowController?
    private var cachedFolderFinder: FolderFinder?
    
    private var documentObserver: NotificationCenter.ObservationToken?
    
    /// The currently active window controller for this directory document.
    private var activeWindowController: DocumentWindowController? {
        
        if let mainController = NSApp.mainWindow?.windowController as? DocumentWindowController,
           self.directoryWindowControllers.contains(where: { $0 === mainController })
        {
            return mainController
        }
        if let keyController = NSApp.keyWindow?.windowController as? DocumentWindowController,
           self.directoryWindowControllers.contains(where: { $0 === keyController })
        {
            return keyController
        }
        if let lastActiveWindowController,
           self.directoryWindowControllers.contains(where: { $0 === lastActiveWindowController })
        {
            return lastActiveWindowController
        }
        return self.directoryWindowControllers.first
    }
    
    
    // MARK: Document Methods
    
    override nonisolated static var autosavesInPlace: Bool {
        
        true  // for moving location from the proxy icon
    }
    
    
    override nonisolated var fileURL: URL? {
        
        didSet {
            Task { @MainActor in
                NotificationCenter.default.post(NSDocument.DidChangeFileURLMessage(), subject: self)
                
                // workaround the issue that subitem changes are notified only for the location where the presenter was registered (2026-11, macOS 27.2, FB25612177)
                if NSFileCoordinator.filePresenters.contains(where: { $0 === self }) {
                    NSFileCoordinator.removeFilePresenter(self)
                    NSFileCoordinator.addFilePresenter(self)
                }
            }
        }
    }
    
    
    override var windowForSheet: NSWindow? {
        
        self.activeWindowController?.window ?? super.windowForSheet
    }
    
    
    override func encodeRestorableState(with coder: NSCoder, backgroundQueue queue: OperationQueue) {
        
        super.encodeRestorableState(with: coder, backgroundQueue: queue)
        
        let orderedURLs = self.orderedTabWindowControllers().compactMap { $0.fileDocument?.fileURL }
        let openBookmarks = orderedURLs.compactMap { try? $0.bookmarkData(options: .withSecurityScope) }
        if !openBookmarks.isEmpty {
            coder.encode(openBookmarks, forKey: SerializationKey.openDocuments)
        }
        
        if let fileURL = self.currentDocument?.fileURL,
           let bookmarkData = try? fileURL.bookmarkData(options: .withSecurityScope)
        {
            coder.encode(bookmarkData, forKey: SerializationKey.currentDocument)
        }
    }
    
    
    override func restoreState(with coder: NSCoder) {
        
        super.restoreState(with: coder)
        
        guard let fileURL else { return }
        
        func resolveBookmark(_ data: Data) -> URL? {
            var isStale = false
            guard
                let documentURL = try? URL(resolvingBookmarkData: data, options: .withSecurityScope, bookmarkDataIsStale: &isStale),
                fileURL.isAncestor(of: documentURL),
                documentURL.isReachable
            else { return nil }
            
            return documentURL
        }
        
        let openURLs = (coder.decodeArrayOfObjects(ofClass: NSData.self, forKey: SerializationKey.openDocuments) as? [Data])?
            .compactMap(resolveBookmark) ?? []
        let currentURL = (coder.decodeObject(of: NSData.self, forKey: SerializationKey.currentDocument) as? Data)
            .flatMap(resolveBookmark)
        
        guard !openURLs.isEmpty || currentURL != nil else { return }
        
        Task {
            for url in openURLs {
                await self.openDocument(at: url, inNewTab: true, recordsHistory: false)
            }
            if let currentURL {
                await self.openDocument(at: currentURL, inNewTab: openURLs.isEmpty ? false : nil, recordsHistory: false)
            }
            self.activeWindowController?.fileBrowserViewController?.selectCurrentDocument()
        }
    }
    
    
    override func makeWindowControllers() {
        
        if self.windowControllers.isEmpty {
            let windowController = DocumentWindowController(directoryDocument: self)
            self.addWindowController(windowController)
            self.lastActiveWindowController = windowController
        }
        
        NotificationCenter.default.post(DidMakeWindowMessage(), subject: self)
        
        // observe document updates for the edited marker in the close button and native tabs
        if self.documentObserver == nil {
            self.documentObserver = NotificationCenter.default.addObserver(for: TextDocument.DidUpdateChangeMessage.self) { [unowned self] _ in
                self.updateEditedStates()
            }
        }
    }
    
    
    override nonisolated func read(from url: URL, ofType typeName: String) throws {
        
        assert(url == self.fileURL)
        
        let file = try File(at: url)
        
        MainActor.assumeIsolated {
            self.fileNode = FileNode(file: file)
            self.synchronizeTabTitles()
        }
    }
    
    
    @available(*, unavailable)
    override func data(ofType typeName: String) throws -> Data {
        
        fatalError("\(self.className) is readonly")
    }
    
    
    override func move(to url: URL) async throws {
        
        try await super.move(to: url)
        
        // remake node tree
        self.fileNode?.move(to: url)
        self.notifyNodeUpdate(at: self.fileNode)
    }
    
    
    override func revert(toContentsOf url: URL, ofType typeName: String) throws {
        
        try super.revert(toContentsOf: url, ofType: typeName)
        
        self.notifyNodeUpdate(at: self.fileNode)
    }
    
    
    override func shouldCloseWindowController(_ windowController: NSWindowController, delegate: Any?, shouldClose shouldCloseSelector: Selector?, contextInfo: UnsafeMutableRawPointer?) {
        
        Task {
            let documentsToCheck: [DataDocument] = if self.directoryWindowControllers.count > 1,
                                                      let closingController = windowController as? DocumentWindowController
            {
                if let fileDocument = closingController.fileDocument,
                   fileDocument.isDocumentEdited,
                   !self.directoryWindowControllers.contains(where: { $0 !== closingController && $0.fileDocument === fileDocument })
                {
                    [fileDocument]
                } else {
                    []
                }
            } else {
                self.documents.filter(\.isDocumentEdited)
            }
            
            let targetController = (windowController as? DocumentWindowController) ?? self.activeWindowController
            
            // save unsaved changes in the file documents before closing
            var canClose = true
            for document in documentsToCheck {
                let previousController = document.windowController
                if previousController == nil {
                    document.windowController = targetController
                }
                
                // ask to the user one-by-one
                let allowed = await document.canClose()
                
                if previousController == nil {
                    document.windowController = nil
                }
                
                guard allowed else {
                    canClose = false
                    break
                }
            }
            
            DelegateContext(delegate: delegate, selector: shouldCloseSelector, contextInfo: contextInfo).perform(from: self, flag: canClose)
        }
    }
    
    
    override func close() {
        
        super.close()
        
        for document in self.documents {
            document.close()
        }
        self.documents.removeAll()
        self.currentDocument = nil
        self.lastActiveWindowController = nil
        self.cachedFolderFinder = nil
        self.documentObserver = nil
    }
    
    
    // MARK: File Presenter Methods
    
    override nonisolated func presentedSubitemDidChange(at url: URL) {
        
        // the following APIs are not called correctly:
        // - subitem moved (presentedSubitem(at:didMoveTo:))
        // - new subitem added (presentedSubitemDidAppear(at:))
        
        // remake node tree if needed
        Task { @MainActor in
            guard let node = self.fileNode?.invalidateChildren(at: url) else { return }
            
            self.notifyNodeUpdate(at: node)
        }
    }
    
    
    override nonisolated func presentedItemDidMove(to newURL: URL) {
        
        super.presentedItemDidMove(to: newURL)
        
        // remake fileURLs with the new location
        Task { @MainActor in
            self.fileNode?.move(to: newURL)
            self.notifyNodeUpdate(at: self.fileNode)
        }
    }
    
    
    // MARK: Action Messages
    
    /// Opens the selected file as plain text, bypassing type detection.
    @IBAction func openDocumentAsPlainText(_ sender: NSMenuItem) {
        
        guard let fileURL = sender.representedObject as? URL else { return }
        
        Task {
            await self.openDocument(at: fileURL, asPlainText: true)
        }
    }
    
    
    /// Opens the link destination of selected file as plain text.
    @IBAction func openOriginalDocumentAsPlainText(_ sender: NSMenuItem) {
        
        guard let fileURL = sender.representedObject as? URL else { return }
        
        assert((try? fileURL.isDirectory) != true)
        
        var resolvedURL: URL
        do {
            resolvedURL = try URL(resolvingAliasFileAt: fileURL)
            try resolvedURL.grantAccess()
        } catch is CancellationError {
            return
        } catch {
            return self.presentErrorAsSheet(error)
        }
        
        Task {
            await self.openDocument(at: resolvedURL, asPlainText: true)
        }
    }
    
    
    // MARK: Public Methods
    
    /// Returns the opened document at the given file node.
    ///
    /// - Parameter node: The file node to find.
    /// - Returns: A document if found.
    func openedDocument(at node: FileNode) -> DataDocument? {
        
        self.documents.first { $0.fileURL == node.file.fileURL }
    }
    
    
    /// Opens a document as a member.
    ///
    /// This method opens the alias destination instead, only if the URL already has permission.
    ///
    /// - Parameters:
    ///   - fileURL: The file URL of the document to open.
    ///   - asPlainText: If `true`, the document is forcibly opened as a plain text file.
    ///   - prefersOriginal: If `true`, opens the alias destination only if the URL already has permission. Otherwise, opens the original file.
    ///   - inNewTab: Whether to open the document in a new native window tab; `nil` respects the user's window tabbing preference.
    ///   - sourceWindowController: The window controller that initiated opening the document, if any.
    ///   - recordsHistory: If `true`, records the opened document in the document history.
    /// - Returns: Return `true` if the document of the given file did successfully open.
    @discardableResult func openDocument(at fileURL: URL, asPlainText: Bool = false, prefersOriginal: Bool = false, inNewTab: Bool? = nil, sourceWindowController: DocumentWindowController? = nil, recordsHistory: Bool = true) async -> Bool {
        
        let sourceController = sourceWindowController ?? self.activeWindowController
        
        if let activeDocument = sourceController?.fileDocument ?? self.currentDocument,
           fileURL == activeDocument.fileURL,
           !asPlainText || activeDocument is TextDocument
        {
            if let sourceController {
                self.selectWindowController(sourceController)
            }
            return true  // already open and active
        }
        
        // open alias target if the URL already has permission
        var fileURL = fileURL
        if prefersOriginal,
           let resolvedURL = try? URL(resolvingAliasFileAt: fileURL),
           (try? resolvedURL.isReadable) == true
        {
            if let activeDocument = sourceController?.fileDocument ?? self.currentDocument,
               resolvedURL == activeDocument.fileURL,
               !asPlainText || activeDocument is TextDocument
            {
                if let sourceController {
                    self.selectWindowController(sourceController)
                }
                return true  // already open and active
            }
            
            fileURL = resolvedURL
        }
        
        // switch to an existing tab if the file is already open in another tab of this directory document
        if let existingController = self.directoryWindowControllers.first(where: { $0.fileDocument?.fileURL == fileURL }),
           let existingDocument = existingController.fileDocument
        {
            if !asPlainText || existingDocument is TextDocument {
                self.selectWindowController(existingController)
                if let sourceController, sourceController !== existingController {
                    sourceController.fileBrowserViewController?.selectCurrentDocument()
                }
                if recordsHistory {
                    self.recordDocumentHistory(document: existingDocument, opensAsPlainText: asPlainText)
                }
                return true
            }
        }
        
        let opensInNewTab = inNewTab ?? Self.prefersOpeningInTab
        let previewControllerToReplace = self.directoryWindowControllers.first(where: { $0.fileDocument?.fileURL == fileURL && $0.fileDocument is PreviewDocument })
        
        // existing document
        if let document = NSDocumentController.shared.document(for: fileURL) as? TextDocument {
            if self.documents.contains(document) {
                self.display(document,
                             inNewTab: opensInNewTab,
                             sourceController: sourceController,
                             replacingController: previewControllerToReplace,
                             isNewlyOpened: false)
                if recordsHistory {
                    self.recordDocumentHistory(document: document, opensAsPlainText: asPlainText)
                }
                return true
                
            } else {
                return await withCheckedContinuation { continuation in
                    self.presentErrorAsSheet(DirectoryDocumentError.alreadyOpen(fileURL)) { _ in
                        document.showWindows()
                        continuation.resume(returning: false)
                    }
                }
            }
        }
        
        let contentType = (try? fileURL.resourceValues(forKeys: [.contentTypeKey]).contentType) ?? .data
        
        // make document
        let document: NSDocument
        do {
            document = (asPlainText || Self.shouldOpen(url: fileURL, ofType: contentType))
                ? try NSDocumentController.shared.makeDocument(withContentsOf: fileURL, ofType: contentType.identifier)
                : try PreviewDocument(contentsOf: fileURL, ofType: contentType.identifier)
        } catch {
            self.presentErrorAsSheet(error)
            return false
        }
        
        guard let document = document as? DataDocument else { return false }
        
        self.documents.append(document)
        NSDocumentController.shared.addDocument(document)
        
        self.display(document,
                     inNewTab: opensInNewTab,
                     sourceController: sourceController,
                     replacingController: previewControllerToReplace,
                     isNewlyOpened: true)
        if recordsHistory {
            self.recordDocumentHistory(document: document, opensAsPlainText: asPlainText)
        }
        
        return true
    }
    
    
    /// Opens a new empty native window tab in this directory document.
    ///
    /// - Parameter sourceWindowController: The tab window controller to attach the new tab to.
    /// - Returns: The newly created window controller.
    @discardableResult func openNewTab(relativeTo sourceWindowController: DocumentWindowController? = nil) -> DocumentWindowController {
        
        let sourceController = sourceWindowController ?? self.activeWindowController
        let newController = self.makeTabbedWindowController(document: nil, relativeTo: sourceController)
        
        self.lastActiveWindowController = newController
        self.currentDocument = nil
        self.synchronizeTabTitles()
        self.updateEditedStates()
        
        return newController
    }
    
    
    /// Updates state when one of this directory document's window controllers becomes active.
    ///
    /// - Parameter windowController: The window controller that became active.
    func windowControllerDidBecomeActive(_ windowController: DocumentWindowController) {
        
        guard self.directoryWindowControllers.contains(where: { $0 === windowController }) else { return }
        
        self.lastActiveWindowController = windowController
        self.currentDocument = windowController.fileDocument
    }
    
    
    /// Cleans up tab state when one of this directory document's window controllers closes.
    ///
    /// - Parameter windowController: The window controller that is closing.
    func windowControllerWillClose(_ windowController: DocumentWindowController) {
        
        let closingDocument = windowController.fileDocument
        windowController.fileDocument = nil
        
        if let closingDocument,
           !self.directoryWindowControllers.contains(where: { $0 !== windowController && $0.fileDocument === closingDocument })
        {
            closingDocument.windowController = nil
            closingDocument.close()
            self.documents.removeFirst(element: closingDocument)
        }
        
        if self.lastActiveWindowController === windowController {
            let remaining = self.directoryWindowControllers.filter { $0 !== windowController }
            let nextController: DocumentWindowController? = if let selectedWindow = windowController.window?.tabGroup?.selectedWindow,
                                                               selectedWindow !== windowController.window,
                                                               let selectedController = remaining.first(where: { $0.window === selectedWindow })
            {
                selectedController
            } else {
                remaining.first
            }
            
            self.lastActiveWindowController = nextController
            self.currentDocument = nextController?.fileDocument
        }
        
        self.synchronizeTabTitles()
        self.updateEditedStates()
        self.invalidateRestorableState()
    }
    
    
    /// Updates titles and tooltips for all open tabs of this directory document.
    func synchronizeTabTitles() {
        
        for windowController in self.directoryWindowControllers {
            windowController.synchronizeWindowTitleWithDocumentName()
        }
    }
    
    
    /// Synchronizes folder expansion in sibling file browsers of this directory document.
    ///
    /// - Parameters:
    ///   - node: The folder node whose expansion state changed.
    ///   - isExpanded: Whether the folder is now expanded.
    ///   - source: The file browser where the expansion change originated.
    func didToggleFolderExpansion(_ node: FileNode, isExpanded: Bool, from source: FileBrowserViewController) {
        
        for browser in self.fileBrowserViewControllers where browser !== source {
            browser.setFolderExpansion(node, isExpanded: isExpanded)
        }
    }
    
    
    /// Notifies sibling file browsers that a node's children were updated by another tab's file browser.
    ///
    /// - Parameters:
    ///   - node: The node whose children changed.
    ///   - source: The file browser that already applied the update.
    func notifySiblingFileBrowsers(at node: FileNode?, excluding source: FileBrowserViewController) {
        
        guard let node else { return }
        
        for browser in self.fileBrowserViewControllers where browser !== source {
            browser.didUpdateNode(at: node)
        }
    }
    
    
    /// Creates an empty file in the given file node.
    ///
    /// - Parameter parentNode: The file node where creates a new file.
    /// - Returns: The file node created.
    @discardableResult func addFile(at parentNode: FileNode) throws -> FileNode {
        
        assert(parentNode.file.isDirectory)
        
        let name = String(localized: "Untitled", comment: "default name")
        let pathExtension = (try? SyntaxManager.shared.setting(name: UserDefaults.standard[.syntax]))?.fileMap.extensions?.first
        let fileURL = parentNode.file.fileURL.appending(component: name).appendingPathExtension(pathExtension ?? "").appendingUniqueNumber()
        
        var coordinationError: NSError?
        var writingError: any Error?
        NSFileCoordinator(filePresenter: self).coordinate(writingItemAt: fileURL, error: &coordinationError) { newURL in
            do {
                try Data().write(to: newURL, options: .withoutOverwriting)
            } catch {
                writingError = error
            }
        }
        
        if let error = coordinationError ?? writingError {
            throw error
        }
        
        let file = File(at: fileURL, isDirectory: false)
        let node = FileNode(file: file, parent: parentNode)
        parentNode.addNode(node)
        
        return node
    }
    
    
    /// Creates a folder at the same level in the given file node.
    ///
    /// - Parameter parentNode: The file node where creates a new file.
    /// - Returns: The file node created.
    @discardableResult func addFolder(at parentNode: FileNode) throws -> FileNode {
        
        assert(parentNode.file.isDirectory)
        
        let name = String(localized: "untitled folder", comment: "default folder name for new creation")
        let folderURL = parentNode.file.fileURL.appending(component: name).appendingUniqueNumber()
        
        var coordinationError: NSError?
        var writingError: any Error?
        NSFileCoordinator(filePresenter: self).coordinate(writingItemAt: folderURL, error: &coordinationError) { newURL in
            do {
                try FileManager.default.createDirectory(at: newURL, withIntermediateDirectories: true)
            } catch {
                writingError = error
            }
        }
        
        if let error = coordinationError ?? writingError {
            throw error
        }
        
        let file = File(at: folderURL, isDirectory: true)
        let node = FileNode(file: file, parent: parentNode)
        parentNode.addNode(node)
        
        return node
    }
    
    
    /// Renames the file at the given `fileURL` with a new name.
    ///
    /// - Parameters:
    ///   - node: The file node to rename.
    ///   - name: The new filename.
    func renameItem(at node: FileNode, with name: String) throws {
        
        // validate new name
        guard name.utf8.count <= Int(NAME_MAX) else {
            throw InvalidNameError.tooLong
        }
        guard !name.isEmpty else {
            throw InvalidNameError.empty
        }
        guard !name.contains("/") else {
            throw InvalidNameError.invalidCharacter("/")
        }
        guard !name.contains(":") else {
            throw InvalidNameError.invalidCharacter(":")
        }
        guard !name.contains(where: \.isNewline) else {
            throw InvalidNameError.newLine
        }
        
        let openDocument = self.documents.first { $0.fileURL == node.file.fileURL }
        let newURL = node.file.fileURL.deletingLastPathComponent().appending(component: name)
        
        do {
            try self.moveFile(from: node.file.fileURL, to: newURL)
        } catch let error as CocoaError where error.errorCode == CocoaError.fileWriteFileExists.rawValue {
            throw InvalidNameError.duplicated(name: name)
        } catch {
            throw error
        }
        
        if let document = openDocument as? TextDocument {
            // -> At this point, the document hasn’t updated its fileURL yet.
            document.invalidateSyntax(filename: name)
        }
        
        node.rename(with: name)
        self.synchronizeTabTitles()
    }
    
    
    /// Moves the file node to another file node.
    ///
    /// - Parameters:
    ///   - node: The node to move.
    ///   - destinationNode: The new parent node.
    func moveItem(at node: FileNode, to destinationNode: FileNode) throws {
        
        assert(destinationNode.file.isDirectory)
        
        let destinationURL = destinationNode.file.fileURL.appending(component: node.file.name)
            .appendingUniqueNumber()
        try self.moveFile(from: node.file.fileURL, to: destinationURL)
        
        node.move(to: destinationNode, fileURL: destinationURL)
    }
    
    
    /// Copies the file at the given `fileURL` to the given node.
    ///
    /// - Parameters:
    ///   - fileURL: The URL of the source file.
    ///   - destinationNode: The destination parent node.
    /// - Returns: The file node created.
    func copyItem(at fileURL: URL, to destinationNode: FileNode) throws -> FileNode {
        
        assert(destinationNode.file.isDirectory)
        
        let destinationURL = destinationNode.file.fileURL.appending(component: fileURL.lastPathComponent)
            .appendingUniqueNumber()
        
        try self.copyFile(from: fileURL, to: destinationURL)
        
        let file = try File(at: destinationURL)
        let node = FileNode(file: file, parent: destinationNode)
        destinationNode.addNode(node)
        
        return node
    }
    
    
    /// Duplicates the file/folder at the given `fileURL`.
    ///
    /// - Parameters:
    ///   - node: The file node to duplicate.
    /// - Returns: The file node created.
    func duplicateItem(at node: FileNode) throws -> FileNode {
        
        let format = NumberingFormat { base in
            String(localized: "FileCopyFormat.single", defaultValue: "\(base) copy",
                   comment: "duplicated form of filename")
        } numbered: { base, count in
            // -> `NumberingFormat` reads the number only in ASCII digits without grouping separators.
            String(localized: "FileCopyFormat.numbered", defaultValue: "\(base) copy \(count)",
                   locale: Locale(identifier: "en_US_POSIX"),
                   comment: "duplicated form of filename with number")
        }
        let duplicatedURL = node.file.fileURL.appendingUniqueNumber(format: format)
        
        try self.copyFile(from: node.file.fileURL, to: duplicatedURL)
        
        let file = try File(at: duplicatedURL)
        let duplicatedNode = FileNode(file: file, parent: node.parent)
        node.parent?.addNode(duplicatedNode)
        
        return duplicatedNode
    }
    
    
    /// Properly moves the item to the trash.
    ///
    /// - Parameters:
    ///   - node: The file node to move to the Trash.
    func trashItem(_ node: FileNode) throws {
        
        let documentsToClose = self.documents.filter { document in
            guard let fileURL = document.fileURL else { return false }
            
            return fileURL == node.file.fileURL || (node.file.isDirectory && node.file.fileURL.isAncestor(of: fileURL))
        }
        
        var trashedURL: NSURL?
        var coordinationError: NSError?
        var trashError: any Error?
        NSFileCoordinator(filePresenter: self).coordinate(writingItemAt: node.file.fileURL, options: .forDeleting, error: &coordinationError) { newURL in
            do {
                try FileManager.default.trashItem(at: newURL, resultingItemURL: &trashedURL)
            } catch {
                trashError = error
            }
        }
        
        if let error = coordinationError ?? trashError {
            throw error
        }
        
        guard trashedURL != nil else {
            assertionFailure("This guard should success.")
            throw CocoaError(.fileWriteUnknown)
        }
        
        if !documentsToClose.isEmpty {
            let affectedControllers = self.directoryWindowControllers.filter { controller in
                guard let fileDocument = controller.fileDocument else { return false }
                return documentsToClose.contains(where: { $0 === fileDocument })
            }
            
            for controller in affectedControllers {
                controller.fileDocument?.windowController = nil
                controller.fileDocument = nil
                
                if self.directoryWindowControllers.count > 1 {
                    controller.close()
                    self.removeWindowController(controller)
                } else {
                    controller.fileBrowserViewController?.clearSelection()
                }
            }
            
            for document in documentsToClose {
                document.windowController = nil
                self.documents.removeFirst(element: document)
                document.close()
            }
            
            self.currentDocument = self.activeWindowController?.fileDocument
            self.synchronizeTabTitles()
            self.updateEditedStates()
            self.invalidateRestorableState()
        }
        
        node.removeFromParent()
    }
    
    
    /// Reveals a file in the file browser.
    ///
    /// - Parameter fileURL: The file URL to reveal.
    func revealInFileBrowser(fileURL: URL) {
        
        guard
            let windowController = self.activeWindowController,
            let fileBrowserViewController = windowController.fileBrowserViewController
        else { return assertionFailure() }
        
        (windowController.contentViewController as? WindowContentViewController)?.showFileBrowser(nil)
        
        guard fileBrowserViewController.revealFile(at: fileURL) else {
            return self.presentErrorAsSheet(CocoaError.error(.fileNoSuchFile, url: fileURL))
        }
    }
    
    
    /// Opens the document at a given file URL in a new window.
    ///
    /// - Parameter fileURL: The file URL to open.
    func openInNewWindow(fileURL: URL) {
        
        guard let node = self.fileNode?.node(at: fileURL) else {
            NSDocumentController.shared.openDocument(withContentsOf: fileURL, display: true) { [weak self] _, _, error in
                if let error {
                    self?.presentError(error)
                }
            }
            return
        }
        
        self.openInWindow(at: node)
    }
    
    
    /// Open the document at a given fileURL in a new window.
    ///
    /// If the file is an alias, this method tries to open the linked URL instead.
    ///
    /// - Parameter node: The file node to open.
    func openInWindow(at node: FileNode) {
        
        var fileURL = node.file.fileURL
        
        if node.file.isAlias {
            do {
                fileURL = try URL(resolvingAliasFileAt: fileURL)
                try fileURL.grantAccess(isDirectory: node.file.isFolder)
            } catch is CancellationError {
                return
            } catch {
                // let NSDocumentController handle the error
            }
        }
        
        if let document = self.documents.first(where: { $0.fileURL == fileURL }) {
            // detach the document from the receiver
            let hostingControllers = self.directoryWindowControllers.filter { $0.fileDocument === document }
            for controller in hostingControllers {
                controller.fileDocument = nil
                if self.directoryWindowControllers.count > 1 {
                    controller.close()
                    self.removeWindowController(controller)
                } else {
                    controller.fileBrowserViewController?.clearSelection()
                }
            }
            self.documents.removeFirst(element: document)
            self.currentDocument = self.activeWindowController?.fileDocument
            self.synchronizeTabTitles()
            self.updateEditedStates()
            self.invalidateRestorableState()
            
            if let document = document as? TextDocument {
                // create a new window for the document
                document.windowController = nil
                document.makeWindowControllers()
                document.showWindows()
                return
            }
            
            // reopen the file as a normal document
            // -> A PreviewDocument cannot create its own window.
            document.close()
        }
        
        NSDocumentController.shared.openDocument(withContentsOf: fileURL, display: true) { [weak self] _, _, error in
            if let error {
                self?.presentError(error)
            }
        }
    }
    
    
    /// Opens the item in the document history.
    ///
    /// - Parameter item: The history item to open.
    func openDocumentHistoryItem(_ item: DocumentHistory.Item) async {
        
        let didOpen = await self.openDocument(at: item.url, asPlainText: item.entry.opensAsPlainText, inNewTab: false, recordsHistory: false)
        
        guard didOpen else { return }
        
        self.documentHistory.select(item)
        self.activeWindowController?.fileBrowserViewController?.selectCurrentDocument()
    }
    
    
    // MARK: Private Methods
    
    /// Returns whether the receiver should open a file at the given URL as a text-plain file.
    ///
    /// - Parameters:
    ///   - url: The file URL.
    ///   - type: The file's content type.
    /// - Returns: `true` if the file should be opened as a plain-text.
    private static func shouldOpen(url: URL, ofType type: UTType) -> Bool {
        
        if type.conforms(to: .text) { return true }
        
        // symbolic link and alias file
        if type.conforms(to: .resolvable) { return false }
        
        if type.conforms(to: .unixExecutable) { return false }
        
        if type.conforms(to: .propertyList) {
            // detect binary property list from the magic number
            guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return true }
            
            return !data.starts(with: "bplist".utf8)
        }
        
        // check the default app for the file is CotEditor
        if let appURL = NSWorkspace.shared.urlForApplication(toOpen: url),
           let bundleIdentifier = Bundle(url: appURL)?.bundleIdentifier,
           bundleIdentifier == Bundle.main.bundleIdentifier
        {
            return true
        }
        
        if SyntaxManager.shared.settingName(documentName: url.lastPathComponent) != nil { return true }
        
        return url.pathExtension.isEmpty
    }
    
    
    /// All file browser view controllers across open tabs of this directory document.
    private var fileBrowserViewControllers: [FileBrowserViewController] {
        
        self.directoryWindowControllers.compactMap(\.fileBrowserViewController)
    }
    
    
    /// Returns window controllers ordered according to their native macOS tab bar order.
    private func orderedTabWindowControllers() -> [DocumentWindowController] {
        
        let controllers = self.directoryWindowControllers
        guard let tabWindows = self.activeWindowController?.window?.tabGroup?.windows else {
            return controllers
        }
        
        var ordered: [DocumentWindowController] = []
        for window in tabWindows {
            if let controller = controllers.first(where: { $0.window === window }) {
                ordered.append(controller)
            }
        }
        for controller in controllers where !ordered.contains(where: { $0 === controller }) {
            ordered.append(controller)
        }
        
        return ordered
    }
    
    
    /// Notifies file node update to the UI.
    ///
    /// - Parameter node: The node whose children were changed.
    private func notifyNodeUpdate(at node: FileNode?) {
        
        guard let node else { return }
        
        for fileBrowser in self.fileBrowserViewControllers {
            fileBrowser.didUpdateNode(at: node)
        }
    }
    
    
    /// Displays the given document either in a new native tab or in an existing tab window controller.
    ///
    /// - Parameters:
    ///   - document: The document to display.
    ///   - inNewTab: Whether to open a new native tab when the active tab already displays a document.
    ///   - sourceController: The window controller where the open action originated.
    ///   - replacingController: A window controller displaying a preview of the same URL to replace in place, if any.
    ///   - isNewlyOpened: Whether the document is being displayed for the first time.
    private func display(_ document: DataDocument, inNewTab: Bool, sourceController: DocumentWindowController?, replacingController: DocumentWindowController?, isNewlyOpened: Bool) {
        
        assert(self.documents.contains(document))
        
        if let replacingController {
            self.assign(document, to: replacingController, isNewlyOpened: isNewlyOpened)
            self.selectWindowController(replacingController)
            replacingController.fileBrowserViewController?.selectCurrentDocument()
            if let sourceController, sourceController !== replacingController {
                sourceController.fileBrowserViewController?.selectCurrentDocument()
            }
            
        } else if let sourceController {
            if inNewTab, sourceController.fileDocument != nil {
                let newController = self.makeTabbedWindowController(document: document, relativeTo: sourceController)
                document.windowController = newController
                if isNewlyOpened {
                    document.makeWindowControllers()
                }
                self.lastActiveWindowController = newController
                self.currentDocument = document
                newController.fileBrowserViewController?.selectCurrentDocument()
                sourceController.fileBrowserViewController?.selectCurrentDocument()
            } else {
                self.assign(document, to: sourceController, isNewlyOpened: isNewlyOpened)
                self.selectWindowController(sourceController)
            }
            
        } else {
            self.currentDocument = document
        }
        
        // clean-up
        self.disposeUnusedDocuments()
        self.synchronizeTabTitles()
        self.updateEditedStates()
    }
    
    
    /// Assigns a document to an existing window controller, replacing any previous document shown in that tab.
    ///
    /// - Parameters:
    ///   - document: The document to display in the window controller.
    ///   - windowController: The target window controller.
    ///   - isNewlyOpened: Whether the document is being displayed for the first time.
    private func assign(_ document: DataDocument, to windowController: DocumentWindowController, isNewlyOpened: Bool) {
        
        windowController.fileDocument?.windowController = nil
        document.windowController = windowController
        windowController.fileDocument = document
        self.lastActiveWindowController = windowController
        self.currentDocument = document
        if isNewlyOpened {
            document.makeWindowControllers()
        }
    }
    
    
    /// Creates a new window controller and attaches it as a native macOS tab next to the source window controller.
    ///
    /// - Parameters:
    ///   - document: The initial file document for the tab, or `nil` for an empty tab.
    ///   - sourceController: The window controller whose tab group the new tab joins.
    /// - Returns: The newly created window controller.
    private func makeTabbedWindowController(document: DataDocument?, relativeTo sourceController: DocumentWindowController?) -> DocumentWindowController {
        
        let newController = DocumentWindowController(document: document, directoryDocument: self)
        if let sourceController {
            newController.copySidebarState(from: sourceController)
        }
        
        self.addWindowController(newController)
        
        if let sourceWindow = sourceController?.window,
           let newWindow = newController.window
        {
            sourceWindow.addTabbedWindow(newWindow, ordered: .above)
            sourceWindow.tabGroup?.selectedWindow = newWindow
            if sourceWindow.isVisible {
                newWindow.makeKeyAndOrderFront(nil)
            }
        } else {
            newController.showWindow(nil)
        }
        
        return newController
    }
    
    
    /// Selects and brings the given window controller's native tab to the front.
    ///
    /// - Parameter windowController: The window controller to activate.
    private func selectWindowController(_ windowController: DocumentWindowController) {
        
        self.lastActiveWindowController = windowController
        self.currentDocument = windowController.fileDocument
        
        if let window = windowController.window {
            window.tabGroup?.selectedWindow = window
            if window.isVisible || window.tabGroup?.windows.contains(where: \.isVisible) == true {
                window.makeKeyAndOrderFront(nil)
            }
        }
    }
    
    
    /// Updates the edited indicator on each window controller and its native tab.
    private func updateEditedStates() {
        
        let controllers = self.directoryWindowControllers
        if controllers.count == 1, let onlyController = controllers.first {
            let hasEditedDocuments = self.documents.contains(where: \.isDocumentEdited)
            onlyController.setDocumentEdited(hasEditedDocuments)
            return
        }
        
        for controller in controllers {
            controller.setDocumentEdited(controller.fileDocument?.isDocumentEdited ?? false)
        }
    }
    
    
    /// Records the document in the document history.
    ///
    /// - Parameters:
    ///   - document: The document to record.
    ///   - opensAsPlainText: Whether the document should be opened as plain text when navigating back to it.
    private func recordDocumentHistory(document: DataDocument, opensAsPlainText: Bool) {
        
        guard let fileURL = document.fileURL else { return }
        
        self.documentHistory.record(fileURL: fileURL, opensAsPlainText: opensAsPlainText, fileType: document.fileType.flatMap(UTType.init))
    }
    
    
    /// Disposes unused documents.
    private func disposeUnusedDocuments() {
        
        let displayedDocuments = self.directoryWindowControllers.compactMap(\.fileDocument)
        
        // -> postpone closing opened document if edited or displayed in an open tab
        for document in self.documents
        where !document.isDocumentEdited
           && document !== self.currentDocument
           && !displayedDocuments.contains(where: { $0 === document })
        {
            document.close()
            self.documents.removeFirst(element: document)
        }
        self.invalidateRestorableState()
    }
    
    
    /// Copies the file to a new destination inside the directory.
    ///
    /// - Note: This method doesn't update the file node.
    ///
    /// - Parameters:
    ///   - sourceURL: The source file URL.
    ///   - destinationURL: The destination.
    /// - Throws: A file coordination or copying error.
    private func copyFile(from sourceURL: URL, to destinationURL: URL) throws {
        
        var coordinationError: NSError?
        var copyingError: any Error?
        NSFileCoordinator(filePresenter: self).coordinate(readingItemAt: sourceURL, options: .withoutChanges, writingItemAt: destinationURL, error: &coordinationError) { newSourceURL, newDestinationURL in
            do {
                try FileManager.default.copyItem(at: newSourceURL, to: newDestinationURL)
            } catch {
                copyingError = error
            }
        }
        
        if let error = coordinationError ?? copyingError {
            throw error
        }
    }
    
    
    /// Moves the file to a new destination inside the directory.
    ///
    /// - Note: This method doesn't update the file node.
    ///
    /// - Parameters:
    ///   - sourceURL: The current file URL.
    ///   - destinationURL: The destination.
    private func moveFile(from sourceURL: URL, to destinationURL: URL) throws {
        
        var coordinationError: NSError?
        var movingError: any Error?
        NSFileCoordinator(filePresenter: self).coordinate(writingItemAt: sourceURL, options: .forMoving, writingItemAt: destinationURL, options: .forMoving, error: &coordinationError) { newSourceURL, newDestinationURL in
            do {
                try FileManager.default.moveItem(at: newSourceURL, to: newDestinationURL)
            } catch {
                movingError = error
            }
        }
        
        if let error = coordinationError ?? movingError {
            throw error
        }
    }
}


private enum DirectoryDocumentError: LocalizedError {
    
    case alreadyOpen(URL)
    
    
    var errorDescription: String? {
        
        switch self {
            case .alreadyOpen(let fileURL):
                String(localized: "DirectoryDocumentError.alreadyOpen.description",
                       defaultValue: "The file “\(fileURL.lastPathComponent)” is already open in another window.")
        }
    }
    
    
    var recoverySuggestion: String? {
        
        switch self {
            case .alreadyOpen:
                String(localized: "DirectoryDocumentError.alreadyOpen.recoverySuggestion",
                       defaultValue: "To open it in this window, close the existing window first.",
                       comment: "“it” is the file in description.")
        }
    }
}
