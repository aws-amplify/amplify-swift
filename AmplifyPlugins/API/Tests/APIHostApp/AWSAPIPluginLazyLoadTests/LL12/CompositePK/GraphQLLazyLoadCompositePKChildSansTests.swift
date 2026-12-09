//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import Combine
import Foundation
import XCTest

import AWSPluginsCore
@testable import Amplify

extension GraphQLLazyLoadCompositePKTests {

    // MARK: - CompositePKParent / ChildSansBelongsTo

    func initChildSansBelongsTo(with parent: CompositePKParent) -> ChildSansBelongsTo {
        ChildSansBelongsTo(
            childId: UUID().uuidString,
            content: "content",
            compositePKParentChildrenSansBelongsToCustomId: parent.customId,
            compositePKParentChildrenSansBelongsToContent: parent.content
        )
    }

    func testSaveChildSansBelongsTo() async throws {
        await setup(withModels: CompositePKModels())

        let parent = initParent()
        let savedParent = try await mutate(.create(parent))
        let child = initChildSansBelongsTo(with: savedParent)
        try await mutate(.create(child))
    }

    func testUpdateChildSansBelongsTo() async throws {
        await setup(withModels: CompositePKModels())
        let parent = initParent()
        let savedParent = try await mutate(.create(parent))
        let child = initChildSansBelongsTo(with: parent)
        var savedChild = try await mutate(.create(child))
        XCTAssertEqual(savedChild.compositePKParentChildrenSansBelongsToCustomId, savedParent.customId)
        XCTAssertEqual(savedChild.compositePKParentChildrenSansBelongsToContent, savedParent.content)

        // update the child to a new parent
        let newParent = initParent()
        let savedNewParent = try await mutate(.create(newParent))
        savedChild.compositePKParentChildrenSansBelongsToCustomId = savedNewParent.customId
        savedChild.compositePKParentChildrenSansBelongsToContent = savedNewParent.content
        let updatedChild = try await mutate(.update(savedChild))
        XCTAssertEqual(updatedChild.compositePKParentChildrenSansBelongsToCustomId, savedNewParent.customId)
        XCTAssertEqual(updatedChild.compositePKParentChildrenSansBelongsToContent, savedNewParent.content)
    }

    func testDeleteChildSansBelongsTo() async throws {
        await setup(withModels: CompositePKModels())
        let parent = initParent()
        let savedParent = try await mutate(.create(parent))
        let child = initChildSansBelongsTo(with: parent)
        let savedChild = try await mutate(.create(child))

        try await mutate(.delete(savedChild))
        try await assertModelDoesNotExist(savedChild)

        try await mutate(.delete(savedParent))
        try await assertModelDoesNotExist(savedParent)
    }

    func testGetChildSansBelongsTo() async throws {
        await setup(withModels: CompositePKModels())
        let parent = initParent()
        let savedParent = try await mutate(.create(parent))
        let child = initChildSansBelongsTo(with: parent)
        let savedChild = try await mutate(.create(child))

        // query parent and load the children
        let queriedParent = try await query(.get(
            CompositePKParent.self,
            byIdentifier: .identifier(
                customId: savedParent.customId,
                content: savedParent.content
            )
        ))!

        assertList(queriedParent.childrenSansBelongsTo!, state: .isNotLoaded(
            associatedIdentifiers: [
                queriedParent.customId,
                queriedParent.content
            ],
            associatedFields: ["compositePKParentChildrenSansBelongsToCustomId", "compositePKParentChildrenSansBelongsToContent"]
        ))
        try await queriedParent.childrenSansBelongsTo?.fetch()
        assertList(queriedParent.childrenSansBelongsTo!, state: .isLoaded(count: 1))

        // query children and verify the parent - ChildSansBelongsTo
        let queriedChildSansBelongsTo = try await query(.get(
            ChildSansBelongsTo.self,
            byIdentifier: .identifier(
                childId: savedChild.childId,
                content: savedChild.content
            )
        ))!
        XCTAssertEqual(queriedChildSansBelongsTo.compositePKParentChildrenSansBelongsToCustomId, savedParent.customId)
        XCTAssertEqual(queriedChildSansBelongsTo.compositePKParentChildrenSansBelongsToContent, savedParent.content)
    }

    func testListChildSansBelongsTo() async throws {
        await setup(withModels: CompositePKModels())
        let parent = initParent()
        let savedParent = try await mutate(.create(parent))
        let child = initChildSansBelongsTo(with: savedParent)
        try await mutate(.create(child))

        var queriedChild = try await listQuery(.list(
            ChildSansBelongsTo.self,
            where: ChildSansBelongsTo.keys.childId == child.childId && ChildSansBelongsTo.keys.content == child.content
        ))
        while queriedChild.hasNextPage() {
            queriedChild = try await queriedChild.getNextPage()
        }
        assertList(queriedChild, state: .isLoaded(count: 1))
    }

    /// Tests that an `onCreate` subscription receives a new `ChildSansBelongsTo`.
    ///
    /// - Given: The API plugin configured with `CompositePKModels`
    /// - When:
    ///    - Subscribe to `onCreate` events of `ChildSansBelongsTo`
    ///    - Create a `CompositePKParent`, then a child of it
    /// - Then:
    ///    - The child's event arrives
    ///
    func testSubscribeChildSansBelongsToOnCreate() async throws {
        await setup(withModels: CompositePKModels())
        let parent = initParent()
        let child = initChildSansBelongsTo(with: parent)
        let (onCreate, subscription) = try await subscribe(of: ChildSansBelongsTo.self, type: .onCreate) { createdChild in
            createdChild.identifier == child.identifier
        }

        try await mutate(.create(parent))
        try await mutate(.create(child))
        await fulfillment(of: [onCreate], timeout: subscriptionTimeout)
        subscription.cancel()
    }

    /// Tests that an `onUpdate` event for a `ChildSansBelongsTo` moved to another parent carries the new parent's key.
    ///
    /// - Given: The API plugin configured with `CompositePKModels`
    /// - When:
    ///    - Subscribe to `onUpdate` events of `ChildSansBelongsTo`
    ///    - Create two `CompositePKParent`s and a child of the first, then move the child to the second
    /// - Then:
    ///    - The child's event arrives with the second parent's `customId`
    ///
    func testSubscribeChildSansBelongsToOnUpdate() async throws {
        await setup(withModels: CompositePKModels())
        let parent = initParent()
        let newParent = initParent()
        let child = initChildSansBelongsTo(with: parent)
        let (onUpdate, subscription) = try await subscribe(of: ChildSansBelongsTo.self, type: .onUpdate) { updatedChild in
            updatedChild.identifier == child.identifier
                && updatedChild.compositePKParentChildrenSansBelongsToCustomId == newParent.customId
        }

        try await mutate(.create(parent))
        try await mutate(.create(newParent))
        var savedChild = try await mutate(.create(child))
        savedChild.compositePKParentChildrenSansBelongsToCustomId = newParent.customId
        savedChild.compositePKParentChildrenSansBelongsToContent = newParent.content
        try await mutate(.update(savedChild))
        await fulfillment(of: [onUpdate], timeout: subscriptionTimeout)
        subscription.cancel()
    }

    /// Tests that an `onDelete` subscription receives a deleted `ChildSansBelongsTo`.
    ///
    /// - Given: The API plugin configured with `CompositePKModels`
    /// - When:
    ///    - Subscribe to `onDelete` events of `ChildSansBelongsTo`
    ///    - Create a `CompositePKParent` and a child of it, then delete the child
    /// - Then:
    ///    - The child's event arrives
    ///
    func testSubscribeChildSansBelongsToOnDelete() async throws {
        await setup(withModels: CompositePKModels())
        let parent = initParent()
        let child = initChildSansBelongsTo(with: parent)
        let (onDelete, subscription) = try await subscribe(of: ChildSansBelongsTo.self, type: .onDelete) { deletedChild in
            deletedChild.identifier == child.identifier
        }

        try await mutate(.create(parent))
        let savedChild = try await mutate(.create(child))
        try await mutate(.delete(savedChild))
        await fulfillment(of: [onDelete], timeout: subscriptionTimeout)
        subscription.cancel()
    }
}
