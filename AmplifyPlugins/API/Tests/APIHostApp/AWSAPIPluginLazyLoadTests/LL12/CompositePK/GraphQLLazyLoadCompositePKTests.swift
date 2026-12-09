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

final class GraphQLLazyLoadCompositePKTests: GraphQLLazyLoadBaseTest, @unchecked Sendable {

    func testConfigure() async throws {
        await setup(withModels: CompositePKModels())
    }

    func testIncludesAllChildren() async throws {
        await setup(withModels: CompositePKModels())

        let parent = initParent()
        let savedParent = try await mutate(.create(parent))

        let child = initChild(with: savedParent)
        try await mutate(.create(child))
        let implicitChild = initImplicitChild(with: savedParent)
        try await mutate(.create(implicitChild))
        let explicitChild = initStrangeExplicitChild(with: savedParent)
        try await mutate(.create(explicitChild))
        let sansChild = initChildSansBelongsTo(with: savedParent)
        try await mutate(.create(sansChild))

        let request = GraphQLRequest<CompositePKParent>.get(
            CompositePKParent.self,
            byIdentifier: .identifier(
                customId: savedParent.customId,
                content: savedParent.content
            ),
            includes: { parent in
            [parent.children, parent.implicitChildren, parent.strangeChildren, parent.childrenSansBelongsTo]
        }
        )
        let expectedDocument = """
        query GetCompositePKParent {
          getCompositePKParent(content: "\(savedParent.content)", customId: "\(savedParent.customId)") {
            customId
            content
            createdAt
            updatedAt
            __typename
            children {
              items {
                childId
                content
                createdAt
                updatedAt
                parent {
                  customId
                  content
                  __typename
                }
                __typename
              }
            }
            implicitChildren {
              items {
                childId
                content
                createdAt
                updatedAt
                parent {
                  customId
                  content
                  __typename
                }
                __typename
              }
            }
            strangeChildren {
              items {
                strangeId
                content
                createdAt
                updatedAt
                parent {
                  customId
                  content
                  __typename
                }
                __typename
              }
            }
            childrenSansBelongsTo {
              items {
                childId
                content
                compositePKParentChildrenSansBelongsToContent
                compositePKParentChildrenSansBelongsToCustomId
                createdAt
                updatedAt
                __typename
              }
            }
          }
        }
        """
        XCTAssertEqual(request.document, expectedDocument)
        let queriedParent = try await query(request)!
        XCTAssertNotNil(queriedParent)
    }

    /// Tests that an `onCreate` event for a `CompositePKParent` lazy loads its children.
    ///
    /// - Given: The API plugin configured with `CompositePKModels`
    /// - When:
    ///    - Subscribe to `onCreate` events of `CompositePKParent`
    ///    - Create a `CompositePKChild`, then its parent
    /// - Then:
    ///    - The parent's event arrives, and fetching its `children` returns the child
    ///
    func testSubscribeCompositePKParentOnCreate() async throws {
        await setup(withModels: CompositePKModels())
        let parent = initParent()
        let child = initChild(with: parent)
        let (onCreate, subscription) = try await subscribe(of: CompositePKParent.self, type: .onCreate) { createdParent in
            guard createdParent.identifier == parent.identifier else { return false }
            try await createdParent.children?.fetch()
            guard case .some(.loaded(let children)) = createdParent.children?.loadedState else { return false }
            return children.contains { $0.identifier == child.identifier }
        }

        try await mutate(.create(child))
        try await mutate(.create(parent))
        await fulfillment(of: [onCreate], timeout: subscriptionTimeout)
        subscription.cancel()
    }

    /// Tests that an `onUpdate` event for a `CompositePKParent` lazy loads its children.
    ///
    /// - Given: The API plugin configured with `CompositePKModels`
    /// - When:
    ///    - Subscribe to `onUpdate` events of `CompositePKParent`
    ///    - Create a `CompositePKChild` and its parent, then update the parent
    /// - Then:
    ///    - The parent's event arrives, and fetching its `children` returns the child
    ///
    func testSubscribeCompositePKParentOnUpdate() async throws {
        await setup(withModels: CompositePKModels())
        let parent = initParent()
        let child = initChild(with: parent)
        let (onUpdate, subscription) = try await subscribe(of: CompositePKParent.self, type: .onUpdate) { updatedParent in
            guard updatedParent.identifier == parent.identifier else { return false }
            try await updatedParent.children?.fetch()
            guard case .some(.loaded(let children)) = updatedParent.children?.loadedState else { return false }
            return children.contains { $0.identifier == child.identifier }
        }

        try await mutate(.create(child))
        let savedParent = try await mutate(.create(parent))
        // Both fields are in the primary key, so the update only changes `updatedAt`.
        try await mutate(.update(savedParent))
        await fulfillment(of: [onUpdate], timeout: subscriptionTimeout)
        subscription.cancel()
    }

    /// Tests that an `onDelete` event for a `CompositePKParent` lazy loads the children it leaves behind.
    ///
    /// - Given: The API plugin configured with `CompositePKModels`
    /// - When:
    ///    - Subscribe to `onDelete` events of `CompositePKParent`
    ///    - Create a `CompositePKChild` and its parent, then delete the parent
    /// - Then:
    ///    - The parent's event arrives, and fetching its `children` returns the child
    ///
    func testSubscribeCompositePKParentOnDelete() async throws {
        await setup(withModels: CompositePKModels())
        let parent = initParent()
        let child = initChild(with: parent)
        let (onDelete, subscription) = try await subscribe(of: CompositePKParent.self, type: .onDelete) { deletedParent in
            guard deletedParent.identifier == parent.identifier else { return false }
            try await deletedParent.children?.fetch()
            guard case .some(.loaded(let children)) = deletedParent.children?.loadedState else { return false }
            return children.contains { $0.identifier == child.identifier }
        }

        try await mutate(.create(child))
        let savedParent = try await mutate(.create(parent))
        try await mutate(.delete(savedParent))
        await fulfillment(of: [onDelete], timeout: subscriptionTimeout)
        subscription.cancel()
    }
}

extension GraphQLLazyLoadCompositePKTests: DefaultLogger { }

extension GraphQLLazyLoadCompositePKTests {

    struct CompositePKModels: AmplifyModelRegistration {
        let version: String = "version"
        func registerModels(registry: ModelRegistry.Type) {
            ModelRegistry.register(modelType: CompositePKParent.self)
            ModelRegistry.register(modelType: CompositePKChild.self)
            ModelRegistry.register(modelType: ImplicitChild.self)
            ModelRegistry.register(modelType: StrangeExplicitChild.self)
            ModelRegistry.register(modelType: ChildSansBelongsTo.self)
        }
    }

    func initParent() -> CompositePKParent {
        CompositePKParent(
            customId: UUID().uuidString,
            content: "content"
        )
    }
}
