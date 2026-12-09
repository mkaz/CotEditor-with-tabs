//
//  DirectoryDocumentTests.swift
//
//  CotEditor
//  https://coteditor.com
//
//  Created by 1024jp on 2026-04-12.
//
//  ---------------------------------------------------------------------------
//
//  © 2026 1024jp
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
import Foundation
import Testing
import DocumentFile
import URLUtils
@testable import CotEditor

struct DirectoryDocumentTests {
    
    @Test @MainActor func movingFolderToDestinationWithExistingNameUsesActualDestinationURL() throws {
        
        let urls = try self.makeMoveConflictTree()
        defer { try? FileManager.default.removeItem(at: urls.rootURL) }
        
        let document = DirectoryDocument()
        document.fileURL = urls.rootURL
        try document.read(from: urls.rootURL, ofType: "public.folder")
        
        let rootNode = try #require(document.fileNode)
        let movingNode = try #require(rootNode.node(at: urls.folderURL))
        let destinationNode = try #require(rootNode.node(at: urls.destinationURL))
        let leafNode = try #require(rootNode.node(at: urls.leafURL))
        let expectedURL = urls.destinationURL.appending(component: movingNode.file.name).appendingUniqueNumber().standardizedFileURL
        
        try document.moveItem(at: movingNode, to: destinationNode)
        
        #expect(movingNode.parent === destinationNode)
        #expect(self.path(of: movingNode.file.fileURL) == self.path(of: expectedURL))
        #expect(self.path(of: leafNode.file.fileURL) == self.path(of: expectedURL.appending(path: "child/leaf.txt", directoryHint: .notDirectory)))
        #expect(FileManager.default.fileExists(atPath: expectedURL.path(percentEncoded: false)))
    }
    
    
    @Test @MainActor func duplicatingItemNumbersFilenameWithPlainDigits() throws {
        
        let rootURL = try FileManager.default.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: rootURL) }
        
        let fileURL = rootURL.appending(path: "file.txt", directoryHint: .notDirectory)
        try Data().write(to: fileURL)
        
        let document = DirectoryDocument()
        document.fileURL = rootURL
        try document.read(from: rootURL, ofType: "public.folder")
        
        let rootNode = try #require(document.fileNode)
        let originalNode = try #require(rootNode.node(at: fileURL))
        let copyNode = try document.duplicateItem(at: originalNode)
        let numberedNode = try document.duplicateItem(at: copyNode)
        let expectedName = numberedNode.file.name.replacing("2", with: "1000")
        
        try document.renameItem(at: numberedNode, with: numberedNode.file.name.replacing("2", with: "999"))
        
        #expect(try document.duplicateItem(at: numberedNode).file.name == expectedName)
    }
    
    
    @Test @MainActor func persistentObjectRestoresFolderNode() throws {
        
        let urls = try self.makeMoveConflictTree()
        defer { try? FileManager.default.removeItem(at: urls.rootURL) }
        
        let document = DirectoryDocument()
        document.fileURL = urls.rootURL
        try document.read(from: urls.rootURL, ofType: "public.folder")
        
        let viewController = FileBrowserViewController(document: document)
        let outlineView = NSOutlineView()
        let folderNode = try #require(document.fileNode?.node(at: urls.folderURL))
        let object = try #require(viewController.outlineView(outlineView, persistentObjectForItem: folderNode))
        
        #expect(viewController.outlineView(outlineView, itemForPersistentObject: object) as? FileNode === folderNode)
    }
    
    
    @Test @MainActor func directoryWindowAllowsNativeTabbing() throws {
        
        let rootURL = try FileManager.default.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: rootURL) }
        
        let document = DirectoryDocument()
        defer { document.close() }
        document.fileURL = rootURL
        try document.read(from: rootURL, ofType: "public.folder")
        document.makeWindowControllers()
        
        let window = try #require(document.directoryWindowControllers.first?.window)
        #expect(window.tabbingMode != .disallowed)
        #expect(window.tabbingIdentifier == "DirectoryDocument")
    }
    
    
    @Test @MainActor func openingDocumentsUsesNativeWindowTabs() async throws {
        
        let rootURL = try FileManager.default.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: rootURL) }
        
        let firstURL = rootURL.appending(path: "first.txt", directoryHint: .notDirectory)
        let secondURL = rootURL.appending(path: "second.txt", directoryHint: .notDirectory)
        let thirdURL = rootURL.appending(path: "third.txt", directoryHint: .notDirectory)
        try Data("first".utf8).write(to: firstURL)
        try Data("second".utf8).write(to: secondURL)
        try Data("third".utf8).write(to: thirdURL)
        
        let document = DirectoryDocument()
        defer { document.close() }
        document.fileURL = rootURL
        try document.read(from: rootURL, ofType: "public.folder")
        document.makeWindowControllers()
        
        DocumentWindow.tabbingPreference = .always
        defer { DocumentWindow.tabbingPreference = nil }
        
        // first file fills the initial empty tab
        #expect(await document.openDocument(at: firstURL))
        #expect(document.directoryWindowControllers.count == 1)
        #expect(document.currentDocument?.fileURL == firstURL)
        let firstWindow = try #require(document.directoryWindowControllers.first?.window)
        #expect(firstWindow.tab.title == "first.txt")
        
        // reopening the currently active file does not create a duplicate tab
        #expect(await document.openDocument(at: firstURL))
        #expect(document.directoryWindowControllers.count == 1)
        
        // opening a second file creates a second native tab in the same tab group
        #expect(await document.openDocument(at: secondURL))
        #expect(document.directoryWindowControllers.count == 2)
        #expect(document.currentDocument?.fileURL == secondURL)
        let secondWindow = try #require(document.directoryWindowControllers.last?.window)
        #expect(firstWindow.tabGroup === secondWindow.tabGroup)
        #expect(firstWindow.tabGroup?.windows.count == 2)
        #expect(firstWindow.tabGroup?.selectedWindow === secondWindow)
        #expect(secondWindow.tab.title == "second.txt")
        
        // reopening an already-open tab selects it without creating another tab
        #expect(await document.openDocument(at: firstURL))
        #expect(document.directoryWindowControllers.count == 2)
        #expect(document.currentDocument?.fileURL == firstURL)
        #expect(firstWindow.tabGroup?.selectedWindow === firstWindow)
        
        // "Automatically" (.inFullScreen) also opens in a native tab
        DocumentWindow.tabbingPreference = .inFullScreen
        #expect(await document.openDocument(at: thirdURL))
        #expect(document.directoryWindowControllers.count == 3)
        #expect(firstWindow.tabGroup?.windows.count == 3)
        #expect(document.currentDocument?.fileURL == thirdURL)
    }
    
    
    @Test @MainActor func manualTabbingReplacesActiveTabUnlessExplicitlyOpenedInNewTab() async throws {
        
        let rootURL = try FileManager.default.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: rootURL) }
        
        let firstURL = rootURL.appending(path: "first.txt", directoryHint: .notDirectory)
        let secondURL = rootURL.appending(path: "second.txt", directoryHint: .notDirectory)
        let thirdURL = rootURL.appending(path: "third.txt", directoryHint: .notDirectory)
        try Data("first".utf8).write(to: firstURL)
        try Data("second".utf8).write(to: secondURL)
        try Data("third".utf8).write(to: thirdURL)
        
        let document = DirectoryDocument()
        defer { document.close() }
        document.fileURL = rootURL
        try document.read(from: rootURL, ofType: "public.folder")
        document.makeWindowControllers()
        
        DocumentWindow.tabbingPreference = .manual
        defer { DocumentWindow.tabbingPreference = nil }
        
        #expect(await document.openDocument(at: firstURL))
        #expect(document.directoryWindowControllers.count == 1)
        
        // normal open replaces the active tab
        #expect(await document.openDocument(at: secondURL))
        #expect(document.directoryWindowControllers.count == 1)
        #expect(document.currentDocument?.fileURL == secondURL)
        
        // explicit Open in New Tab creates a native tab even when preference is manual
        #expect(await document.openDocument(at: thirdURL, inNewTab: true))
        #expect(document.directoryWindowControllers.count == 2)
        #expect(document.tabFileURLs == [secondURL, thirdURL])
        #expect(document.currentDocument?.fileURL == thirdURL)
    }
    
    
    @Test @MainActor func openNewTabCreatesEmptyNativeTabInSameTabGroup() async throws {
        
        let rootURL = try FileManager.default.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: rootURL) }
        
        let firstURL = rootURL.appending(path: "first.txt", directoryHint: .notDirectory)
        let secondURL = rootURL.appending(path: "second.txt", directoryHint: .notDirectory)
        try Data("first".utf8).write(to: firstURL)
        try Data("second".utf8).write(to: secondURL)
        
        let document = DirectoryDocument()
        defer { document.close() }
        document.fileURL = rootURL
        try document.read(from: rootURL, ofType: "public.folder")
        document.makeWindowControllers()
        
        #expect(await document.openDocument(at: firstURL, inNewTab: true))
        let firstWindow = try #require(document.directoryWindowControllers.first?.window)
        
        let emptyController = document.openNewTab()
        let emptyWindow = try #require(emptyController.window)
        #expect(document.directoryWindowControllers.count == 2)
        #expect(emptyController.fileDocument == nil)
        #expect(document.currentDocument == nil)
        #expect(firstWindow.tabGroup === emptyWindow.tabGroup)
        #expect(firstWindow.tabGroup?.selectedWindow === emptyWindow)
        
        // opening a file while on an empty tab reuses that empty tab
        #expect(await document.openDocument(at: secondURL, inNewTab: true))
        #expect(document.directoryWindowControllers.count == 2)
        #expect(emptyController.fileDocument?.fileURL == secondURL)
        #expect(document.currentDocument?.fileURL == secondURL)
    }
    
    
    @Test @MainActor func nativeTabTitlesDisambiguateDuplicateFilenames() async throws {
        
        let rootURL = try FileManager.default.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: rootURL) }
        
        let alphaDir = rootURL.appending(path: "Alpha", directoryHint: .isDirectory)
        let betaDir = rootURL.appending(path: "Beta", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: alphaDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: betaDir, withIntermediateDirectories: true)
        
        let alphaFile = alphaDir.appending(path: "index.txt", directoryHint: .notDirectory)
        let betaFile = betaDir.appending(path: "index.txt", directoryHint: .notDirectory)
        try Data("alpha".utf8).write(to: alphaFile)
        try Data("beta".utf8).write(to: betaFile)
        
        let document = DirectoryDocument()
        defer { document.close() }
        document.fileURL = rootURL
        try document.read(from: rootURL, ofType: "public.folder")
        document.makeWindowControllers()
        
        #expect(await document.openDocument(at: alphaFile, inNewTab: true))
        let firstWindow = try #require(document.directoryWindowControllers[safe: 0]?.window)
        #expect(firstWindow.tab.title == "index.txt")
        #expect(firstWindow.tab.toolTip == "Alpha/index.txt")
        
        #expect(await document.openDocument(at: betaFile, inNewTab: true))
        let secondWindow = try #require(document.directoryWindowControllers[safe: 1]?.window)
        #expect(firstWindow.tab.title == "index.txt \u{2014} Alpha")
        #expect(secondWindow.tab.title == "index.txt \u{2014} Beta")
        #expect(secondWindow.tab.toolTip == "Beta/index.txt")
    }
    
    
    @Test @MainActor func openingPreviewAsPlainTextReplacesTabInPlace() async throws {
        
        let rootURL = try FileManager.default.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: rootURL) }
        
        let plistURL = rootURL.appending(path: "data.plist", directoryHint: .notDirectory)
        let binaryPlist = try PropertyListSerialization.data(fromPropertyList: ["key": "value"], format: .binary, options: 0)
        try binaryPlist.write(to: plistURL)
        
        let document = DirectoryDocument()
        defer { document.close() }
        document.fileURL = rootURL
        try document.read(from: rootURL, ofType: "public.folder")
        document.makeWindowControllers()
        
        #expect(await document.openDocument(at: plistURL, inNewTab: true))
        #expect(document.directoryWindowControllers.count == 1)
        #expect(document.currentDocument is PreviewDocument)
        
        #expect(await document.openDocument(at: plistURL, asPlainText: true, inNewTab: true))
        #expect(document.directoryWindowControllers.count == 1)
        #expect(document.currentDocument is TextDocument)
    }
    
    
    @Test @MainActor func trashingDocumentClosesItsNativeTab() async throws {
        
        let rootURL = try FileManager.default.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: rootURL) }
        
        let firstURL = rootURL.appending(path: "first.txt", directoryHint: .notDirectory)
        let secondURL = rootURL.appending(path: "second.txt", directoryHint: .notDirectory)
        try Data("first".utf8).write(to: firstURL)
        try Data("second".utf8).write(to: secondURL)
        
        let document = DirectoryDocument()
        defer { document.close() }
        document.fileURL = rootURL
        try document.read(from: rootURL, ofType: "public.folder")
        document.makeWindowControllers()
        
        #expect(await document.openDocument(at: firstURL, inNewTab: true))
        #expect(await document.openDocument(at: secondURL, inNewTab: true))
        #expect(document.directoryWindowControllers.count == 2)
        
        let secondNode = try #require(document.fileNode?.node(at: secondURL))
        try document.trashItem(secondNode)
        
        #expect(document.directoryWindowControllers.count == 1)
        #expect(document.currentDocument?.fileURL == firstURL)
    }
    
    
    @Test @MainActor func closingNativeTabDisposesItsDocument() async throws {
        
        let rootURL = try FileManager.default.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: rootURL) }
        
        let firstURL = rootURL.appending(path: "first.txt", directoryHint: .notDirectory)
        let secondURL = rootURL.appending(path: "second.txt", directoryHint: .notDirectory)
        try Data("first".utf8).write(to: firstURL)
        try Data("second".utf8).write(to: secondURL)
        
        let document = DirectoryDocument()
        defer { document.close() }
        document.fileURL = rootURL
        try document.read(from: rootURL, ofType: "public.folder")
        document.makeWindowControllers()
        
        #expect(await document.openDocument(at: firstURL, inNewTab: true))
        #expect(await document.openDocument(at: secondURL, inNewTab: true))
        #expect(document.directoryWindowControllers.count == 2)
        
        let secondController = try #require(document.directoryWindowControllers.last)
        secondController.close()
        
        #expect(document.directoryWindowControllers.count == 1)
        #expect(document.currentDocument?.fileURL == firstURL)
        #expect(NSDocumentController.shared.document(for: secondURL) == nil)
    }
    
    
    // MARK: Private Methods
    
    private struct MoveConflictTreeURLs {
        
        let rootURL: URL
        let folderURL: URL
        let destinationURL: URL
        let leafURL: URL
    }
    
    
    private func makeMoveConflictTree() throws -> MoveConflictTreeURLs {
        
        let rootURL = try FileManager.default.makeTemporaryDirectory()
        let folderURL = rootURL.appending(path: "folder", directoryHint: .isDirectory)
        let childFolderURL = folderURL.appending(path: "child", directoryHint: .isDirectory)
        let leafURL = childFolderURL.appending(path: "leaf.txt", directoryHint: .notDirectory)
        let destinationURL = rootURL.appending(path: "destination", directoryHint: .isDirectory)
        let conflictingURL = destinationURL.appending(path: "folder", directoryHint: .isDirectory)
        
        try FileManager.default.createDirectory(at: childFolderURL, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: destinationURL, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: conflictingURL, withIntermediateDirectories: true)
        try Data().write(to: leafURL)
        
        return MoveConflictTreeURLs(rootURL: rootURL, folderURL: folderURL, destinationURL: destinationURL, leafURL: leafURL)
    }
    
    
    private func path(of url: URL) -> String {
        
        NSString(string: url.standardizedFileURL.path(percentEncoded: false)).standardizingPath
    }
}
