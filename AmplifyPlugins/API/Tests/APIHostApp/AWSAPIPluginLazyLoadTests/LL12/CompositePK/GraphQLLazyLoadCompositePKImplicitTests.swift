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

    // MARK: - CompositePKParent / ImplicitChild

    func initImplicitChild(with parent: CompositePKParent) -> ImplicitChild {
        ImplicitChild(childId: UUID().uuidString, content: "content", parent: parent)
    }

    func testSaveImplicitChild() async throws {
        await setup(withModels: CompositePKModels())

        let parent = initParent()
        let savedParent = try await mutate(.create(parent))
        let child = initImplicitChild(with: savedParent)
        try await mutate(.create(child))
    }

    func testUpdateImplicitChild() async throws {
        await setup(withModels: CompositePKModels())
        let parent = initParent()
        let savedParent = try await mutate(.create(parent))
        let child = initImplicitChild(with: parent)
        var savedChild = try await mutate(.create(child))
        let loadedParent = try await savedChild.parent
        XCTAssertEqual(loadedParent.identifier, savedParent.identifier)

        // update the child to a new parent
        let newParent = initParent()
        let savedNewParent = try await mutate(.create(newParent))
        savedChild.setParent(savedNewParent)
        let updatedChild = try await mutate(.update(savedChild))
        let loadedNewParent = try await updatedChild.parent
        XCTAssertEqual(loadedNewParent.identifier, savedNewParent.identifier)

    }

    func testDeleteImplicitChild() async throws {
        await setup(withModels: CompositePKModels())
        let parent = initParent()
        let savedParent = try await mutate(.create(parent))
        let child = initImplicitChild(with: parent)
        let savedChild = try await mutate(.create(child))

        try await mutate(.delete(savedChild))
        try await assertModelDoesNotExist(savedChild)
        try await mutate(.delete(savedParent))
        try await assertModelDoesNotExist(savedParent)
    }

    func testGetImplicitChild() async throws {
        await setup(withModels: CompositePKModels())
        let parent = initParent()
        let savedParent = try await mutate(.create(parent))
        let child = initImplicitChild(with: parent)
        let savedChild = try await mutate(.create(child))

        // query parent and load the children
        let queriedParent = try await query(.get(
            CompositePKParent.self,
            byIdentifier: .identifier(
                customId: savedParent.customId,
                content: savedParent.content
            )
        ))!

        assertList(queriedParent.implicitChildren!, state: .isNotLoaded(
            associatedIdentifiers: [
                queriedParent.customId,
                queriedParent.content
            ],
            associatedFields: ["parent"]
        ))
        try await queriedParent.implicitChildren?.fetch()
        assertList(queriedParent.implicitChildren!, state: .isLoaded(count: 1))


        // query child and load the parent - ImplicitChild
        let queriedImplicitChild = try await query(.get(
            ImplicitChild.self,
            byIdentifier: .identifier(
                childId: savedChild.childId,
                content: savedChild.content
            )
        ))!
        assertLazyReference(
            queriedImplicitChild._parent,
            state: .notLoaded(identifiers: [
                .init(name: "customId", value: savedParent.customId),
                .init(name: "content", value: savedParent.content)
            ])
        )
        let loadedParent = try await queriedImplicitChild.parent
        assertLazyReference(
            queriedImplicitChild._parent,
            state: .loaded(model: loadedParent)
        )
    }

    func testListImplicitChild() async throws {
        await setup(withModels: CompositePKModels())
        let parent = initParent()
        let savedParent = try await mutate(.create(parent))
        let child = initImplicitChild(with: savedParent)
        try await mutate(.create(child))

        var queriedChild = try await listQuery(
            .list(
                ImplicitChild.self,
                where: ImplicitChild.keys.childId == child.childId && ImplicitChild.keys.content == child.content
            ))
        while queriedChild.hasNextPage() {
            queriedChild = try await queriedChild.getNextPage()
        }
        assertList(queriedChild, state: .isLoaded(count: 1))
    }

    /// Tests that an `onCreate` event for an `ImplicitChild` lazy loads its parent.
    ///
    /// - Given: The API plugin configured with `CompositePKModels`
    /// - When:
    ///    - Subscribe to `onCreate` events of `ImplicitChild`
    ///    - Create a `CompositePKParent`, then a child of it
    /// - Then:
    ///    - The child's event arrives, and its lazy `parent` loads the parent
    ///
    func testSubscribeImplicitChildOnCreate() async throws {
        await setup(withModels: CompositePKModels())
        let parent = initParent()
        let child = initImplicitChild(with: parent)
        let (onCreate, subscription) = try await subscribe(of: ImplicitChild.self, type: .onCreate) { createdChild in
            guard createdChild.identifier == child.identifier else { return false }
            return try await createdChild.parent.identifier == parent.identifier
        }

        try await mutate(.create(parent))
        try await mutate(.create(child))
        await fulfillment(of: [onCreate], timeout: subscriptionTimeout)
        subscription.cancel()
    }

    /// Tests that an `onUpdate` event for an `ImplicitChild` moved to another parent lazy loads the new parent.
    ///
    /// - Given: The API plugin configured with `CompositePKModels`
    /// - When:
    ///    - Subscribe to `onUpdate` events of `ImplicitChild`
    ///    - Create two `CompositePKParent`s and a child of the first, then move the child to the second
    /// - Then:
    ///    - The child's event arrives, and its lazy `parent` loads the second parent
    ///
    func testSubscribeImplicitChildOnUpdate() async throws {
        await setup(withModels: CompositePKModels())
        let parent = initParent()
        let newParent = initParent()
        let child = initImplicitChild(with: parent)
        let (onUpdate, subscription) = try await subscribe(of: ImplicitChild.self, type: .onUpdate) { updatedChild in
            guard updatedChild.identifier == child.identifier else { return false }
            return try await updatedChild.parent.identifier == newParent.identifier
        }

        try await mutate(.create(parent))
        let savedNewParent = try await mutate(.create(newParent))
        var savedChild = try await mutate(.create(child))
        savedChild.setParent(savedNewParent)
        try await mutate(.update(savedChild))
        await fulfillment(of: [onUpdate], timeout: subscriptionTimeout)
        subscription.cancel()
    }

    /// Tests that an `onDelete` event for an `ImplicitChild` lazy loads its parent.
    ///
    /// - Given: The API plugin configured with `CompositePKModels`
    /// - When:
    ///    - Subscribe to `onDelete` events of `ImplicitChild`
    ///    - Create a `CompositePKParent` and a child of it, then delete the child
    /// - Then:
    ///    - The child's event arrives, and its lazy `parent` loads the parent
    ///
    func testSubscribeImplicitChildOnDelete() async throws {
        await setup(withModels: CompositePKModels())
        let parent = initParent()
        let child = initImplicitChild(with: parent)
        let (onDelete, subscription) = try await subscribe(of: ImplicitChild.self, type: .onDelete) { deletedChild in
            guard deletedChild.identifier == child.identifier else { return false }
            return try await deletedChild.parent.identifier == parent.identifier
        }

        try await mutate(.create(parent))
        let savedChild = try await mutate(.create(child))
        try await mutate(.delete(savedChild))
        await fulfillment(of: [onDelete], timeout: subscriptionTimeout)
        subscription.cancel()
    }
}
