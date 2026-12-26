import Foundation
import Testing

@testable import RadixCore

struct SharedAllocationOwnerAccumulatorTests {
    @Test
    func testWinnerAndCorrectionsAreIndependentOfArrivalOrder() {
        let identity = FileIdentity(device: 1, inode: 42)
        let expectedWinner = claim(identity, owner: "/owner-a", path: "/a", size: 100)
        let tiedPathLoser = claim(identity, owner: "/owner-b", path: "/a", size: 100)
        let laterPathLoser = claim(identity, owner: "/owner-z", path: "/z", size: 100)
        let orders = [
            [expectedWinner, tiedPathLoser, laterPathLoser],
            [expectedWinner, laterPathLoser, tiedPathLoser],
            [tiedPathLoser, expectedWinner, laterPathLoser],
            [tiedPathLoser, laterPathLoser, expectedWinner],
            [laterPathLoser, expectedWinner, tiedPathLoser],
            [laterPathLoser, tiedPathLoser, expectedWinner],
        ]

        for order in orders {
            var accumulator = SharedAllocationOwnerAccumulator()
            for (index, claim) in order.enumerated() {
                accumulator.record(claim)
                if index == 0 {
                    #expect(accumulator.duplicateAllocatedSizeByOwner.isEmpty)
                }
            }

            #expect(
                accumulator.duplicateAllocatedSizeByOwner == [
                    tiedPathLoser.ownerNodeID: 100,
                    laterPathLoser.ownerNodeID: 100,
                ])
        }
    }

    /// Updating shared storage looks up every claim of each entry, so repeated ones multiply.
    @Test
    func testFolderWithManyLinkedClonesHasOneEntryPerIdentity() throws {
        let clone = CloneIdentity(device: 1, cloneID: 7)
        var claims = SharedAllocationOwnerAccumulator()
        for inode in 1...UInt64(50) {
            claims.recordSummarizedMember(
                SharedAllocationClaim(
                    hardLinkIdentity: FileIdentity(device: 1, inode: inode), cloneIdentity: clone,
                    ownerNodeID: "/root/App.app", path: "/root/App.app/\(inode)",
                    allocatedSize: 100, cloneAllocatedSize: 100, linkCount: 2
                ))
        }
        let summary = SharedAllocationDeduplicator.Summary(claims: claims, minimumAllocatedSize: 0)
        let folder = makeTestDirectoryNode(id: "/root/App.app", name: "App.app", children: [])
        let tree = FileTreeStore(root: folder)
        let index = try #require(tree.nodeIndex(id: folder.id))
        var entries: [SharedAllocationIndex.Entry] = []

        tree.withNode(at: index) { SharedAllocationIndex.append($0, at: index, summary: summary, to: &entries) }

        // Two identities can have the same key, so this compares keys instead of counting.
        let keys = Set((1...UInt64(50)).map { SharedAllocationIndex.key(of: FileIdentity(device: 1, inode: $0)) })
            .union([SharedAllocationIndex.key(of: clone)])
        #expect(Set(entries.map { UInt32($0 >> 32) }) == keys)
        #expect(entries.count == keys.count)
    }

    @Test
    func testMergingLocalAccumulatorsAssignsCorrectionsInEitherOrder() {
        let firstIdentity = FileIdentity(device: 3, inode: 10)
        let secondIdentity = FileIdentity(device: 3, inode: 11)
        let firstClaims = [
            claim(firstIdentity, owner: "/package-a/z", path: "/z", size: 64),
            claim(firstIdentity, owner: "/package-a/y", path: "/y", size: 64),
            claim(secondIdentity, owner: "/shared-owner", path: "/b", size: 32),
        ]
        let secondClaims = [
            claim(firstIdentity, owner: "/package-b/a", path: "/a", size: 64),
            claim(secondIdentity, owner: "/shared-owner", path: "/c", size: 32),
        ]
        let firstLocal = SharedAllocationOwnerAccumulator(firstClaims)
        let secondLocal = SharedAllocationOwnerAccumulator(secondClaims)

        var forward = firstLocal
        forward.merge(secondLocal)
        var reverse = secondLocal
        reverse.merge(firstLocal)

        let expected: [String: Int64] = ["/package-a/y": 64, "/package-a/z": 64, "/shared-owner": 32]
        #expect(forward.duplicateAllocatedSizeByOwner == expected)
        #expect(reverse.duplicateAllocatedSizeByOwner == expected)
    }

    @Test
    func testNonpositiveClaimsDoNotCreateOwnersOrCorrections() {
        let identity = FileIdentity(device: 4, inode: 9)
        let accumulator = SharedAllocationOwnerAccumulator([
            claim(identity, owner: "/zero", path: "/zero", size: 0),
            claim(identity, owner: "/negative", path: "/negative", size: -1),
        ])

        #expect(accumulator.isEmpty)
        #expect(accumulator.duplicateAllocatedSizeByOwner.isEmpty)
    }

    @Test
    func testRepeatedHardLinkClaimsCountEachDuplicate() {
        let identity = FileIdentity(device: 5, inode: 20)
        let repeated = claim(identity, owner: "/owner", path: "/file", size: 128)
        let accumulator = SharedAllocationOwnerAccumulator([repeated, repeated, repeated])

        #expect(accumulator.duplicateAllocatedSizeByOwner == [repeated.ownerNodeID: 256])
    }

    @Test
    func testHardLinkCorrectionsSaturateAndMergeClampedTotals() {
        let firstIdentity = FileIdentity(device: 10, inode: 1)
        let secondIdentity = FileIdentity(device: 10, inode: 2)
        let first = SharedAllocationOwnerAccumulator([
            claim(firstIdentity, owner: "/owner", path: "/a", size: .max),
            claim(firstIdentity, owner: "/owner", path: "/b", size: .max),
            claim(firstIdentity, owner: "/owner", path: "/e", size: .max),
        ])
        let second = SharedAllocationOwnerAccumulator([
            claim(secondIdentity, owner: "/owner", path: "/c", size: .max),
            claim(secondIdentity, owner: "/owner", path: "/d", size: .max),
        ])

        #expect(first.duplicateAllocatedSizeByOwner == ["/owner": Int64.max])
        var merged = first
        merged.merge(second)
        #expect(merged.duplicateAllocatedSizeByOwner == ["/owner": Int64.max])
    }

    @Test
    func testCloneCorrectionsAndMaterializedMapCombinationSaturate() {
        let cloneIdentity = CloneIdentity(device: 11, cloneID: 1)
        let cloneAccumulator = SharedAllocationOwnerAccumulator([
            cloneClaim(
                cloneIdentity: cloneIdentity, owner: "/winner", path: "/a",
                totalSize: .max, dataSize: .max
            ),
            cloneClaim(
                cloneIdentity: cloneIdentity, owner: "/loser", path: "/b",
                totalSize: .max, dataSize: .max
            ),
            cloneClaim(
                cloneIdentity: cloneIdentity, owner: "/loser", path: "/c",
                totalSize: .max, dataSize: .max
            ),
        ])

        #expect(cloneAccumulator.duplicateAllocatedSizeByOwner == ["/loser": Int64.max])

        let hardLinkIdentity = FileIdentity(device: 11, inode: 2)
        let combined = SharedAllocationOwnerAccumulator([
            claim(hardLinkIdentity, owner: "/shared", path: "/a", size: .max),
            claim(hardLinkIdentity, owner: "/shared", path: "/b", size: .max),
            cloneClaim(
                cloneIdentity: CloneIdentity(device: 11, cloneID: 3),
                owner: "/winner", path: "/c", totalSize: 1, dataSize: 1
            ),
            cloneClaim(
                cloneIdentity: CloneIdentity(device: 11, cloneID: 3),
                owner: "/shared", path: "/d", totalSize: .max, dataSize: .max
            ),
        ])

        #expect(combined.duplicateAllocatedSizeByOwner == ["/shared": Int64.max])

        let firstCloneID = CloneIdentity(device: 12, cloneID: 1)
        let secondCloneID = CloneIdentity(device: 12, cloneID: 2)
        let firstCloneGroup = SharedAllocationOwnerAccumulator([
            cloneClaim(
                cloneIdentity: firstCloneID, owner: "/clone-owner", path: "/a",
                totalSize: .max, dataSize: .max
            ),
            cloneClaim(
                cloneIdentity: firstCloneID, owner: "/clone-owner", path: "/b",
                totalSize: .max, dataSize: .max
            ),
        ])
        let secondCloneGroup = SharedAllocationOwnerAccumulator([
            cloneClaim(
                cloneIdentity: secondCloneID, owner: "/clone-owner", path: "/c",
                totalSize: .max, dataSize: .max
            ),
            cloneClaim(
                cloneIdentity: secondCloneID, owner: "/clone-owner", path: "/d",
                totalSize: .max, dataSize: .max
            ),
        ])
        var mergedClones = firstCloneGroup
        mergedClones.merge(secondCloneGroup)

        #expect(firstCloneGroup.duplicateAllocatedSizeByOwner == ["/clone-owner": Int64.max])
        #expect(mergedClones.duplicateAllocatedSizeByOwner == ["/clone-owner": Int64.max])
    }

    @Test
    func testCorrectionMaterializationChecksCancellationDuringTraversal() throws {
        let claims = (0..<512).map { index in
            claim(
                FileIdentity(device: 6, inode: UInt64(index)),
                owner: "/owner-\(index)",
                path: "/file-\(index)",
                size: 1
            )
        }
        let accumulator = SharedAllocationOwnerAccumulator(claims)
        var checkCount = 0

        #expect(throws: CancellationError.self) {
            try accumulator.duplicateAllocatedSizeByOwner {
                checkCount += 1
                if checkCount == 2 {
                    throw CancellationError()
                }
            }
        }
        #expect(checkCount == 2)
    }

    @Test
    func testStandaloneCloneCorrectionMaterializationChecksCancellationDuringTraversal() throws {
        let claims = (0..<512).flatMap { index in
            let cloneIdentity = CloneIdentity(device: 7, cloneID: UInt64(index))
            return [
                cloneClaim(
                    cloneIdentity: cloneIdentity,
                    owner: "/winner-\(index)",
                    path: "/a-\(index)",
                    totalSize: 1,
                    dataSize: 1
                ),
                cloneClaim(
                    cloneIdentity: cloneIdentity,
                    owner: "/loser-\(index)",
                    path: "/z-\(index)",
                    totalSize: 1,
                    dataSize: 1
                ),
            ]
        }
        let accumulator = SharedAllocationOwnerAccumulator(claims)
        var checkCount = 0

        #expect(throws: CancellationError.self) {
            try accumulator.duplicateAllocatedSizeByOwner {
                checkCount += 1
                if checkCount == 2 {
                    throw CancellationError()
                }
            }
        }
        #expect(checkCount == 2)
    }

    @Test
    func testMixedCloneCorrectionChecksCancellationDuringHardLinkReduction() throws {
        let claims = (0..<768).flatMap { index in
            let device = UInt64(8)
            let cloneIdentity = CloneIdentity(device: device, cloneID: UInt64(index))
            let hardLinkIdentity = FileIdentity(device: device, inode: UInt64(index * 2))
            return [
                cloneClaim(
                    cloneIdentity: cloneIdentity,
                    owner: "/standalone-\(index)",
                    path: "/a-\(index)",
                    totalSize: 1,
                    dataSize: 1
                ),
                cloneClaim(
                    hardLinkIdentity: hardLinkIdentity,
                    cloneIdentity: cloneIdentity,
                    owner: "/hard-link-\(index)",
                    path: "/z-\(index)",
                    totalSize: 1,
                    dataSize: 1
                ),
            ]
        }
        let accumulator = SharedAllocationOwnerAccumulator(claims)
        var checkCount = 0

        #expect(throws: CancellationError.self) {
            try accumulator.duplicateAllocatedSizeByOwner {
                checkCount += 1
                if checkCount == 3 {
                    throw CancellationError()
                }
            }
        }
        #expect(checkCount == 3)
    }

    @Test
    func testZeroDataCloneDoesNotCreateCloneAccountingState() {
        let device = UInt64(9)
        let cloneIdentity = CloneIdentity(device: device, cloneID: 1)
        let standalone = SharedAllocationOwnerAccumulator([
            cloneClaim(
                cloneIdentity: cloneIdentity,
                owner: "/standalone",
                totalSize: 32,
                dataSize: 0
            )
        ])
        let hardLinkIdentity = FileIdentity(device: device, inode: 2)
        let hardLinked = SharedAllocationOwnerAccumulator([
            cloneClaim(
                hardLinkIdentity: hardLinkIdentity,
                cloneIdentity: cloneIdentity,
                owner: "/hard-link",
                totalSize: 32,
                dataSize: 0
            )
        ])

        #expect(standalone.isEmpty)
        #expect(standalone.duplicateAllocatedSizeByOwner.isEmpty)
        #expect(!(hardLinked.isEmpty))
        #expect(hardLinked.duplicateAllocatedSizeByOwner.isEmpty)
    }

    @Test
    func testHardLinkedCloneEntersCloneAccountingOnlyOnce() {
        let fileIdentity = FileIdentity(device: 1, inode: 10)
        let cloneIdentity = CloneIdentity(device: 1, cloneID: 99)
        let source = cloneClaim(
            hardLinkIdentity: fileIdentity,
            cloneIdentity: cloneIdentity,
            owner: "/a-source",
            totalSize: 100,
            dataSize: 80
        )
        let hardLink = cloneClaim(
            hardLinkIdentity: fileIdentity,
            cloneIdentity: cloneIdentity,
            owner: "/b-hard-link",
            totalSize: 100,
            dataSize: 80
        )
        let cloneWithResourceFork = cloneClaim(
            cloneIdentity: cloneIdentity,
            owner: "/z-clone",
            totalSize: 130,
            dataSize: 80
        )

        let accumulator = SharedAllocationOwnerAccumulator([source, hardLink, cloneWithResourceFork])

        #expect(
            accumulator.duplicateAllocatedSizeByOwner == [
                "/b-hard-link": 100,
                "/z-clone": 80,
            ])
    }

    @Test
    func testStandaloneCloneWinsAcrossMultipleHardLinkedInodes() {
        let cloneIdentity = CloneIdentity(device: 1, cloneID: 100)
        let firstHardLinkIdentity = FileIdentity(device: 1, inode: 20)
        let secondHardLinkIdentity = FileIdentity(device: 1, inode: 21)
        let claims = [
            cloneClaim(
                hardLinkIdentity: firstHardLinkIdentity,
                cloneIdentity: cloneIdentity,
                owner: "/hard-link-b",
                path: "/b",
                totalSize: 100,
                dataSize: 80
            ),
            cloneClaim(
                hardLinkIdentity: secondHardLinkIdentity,
                cloneIdentity: cloneIdentity,
                owner: "/hard-link-c",
                path: "/c",
                totalSize: 130,
                dataSize: 80
            ),
            cloneClaim(
                hardLinkIdentity: secondHardLinkIdentity,
                cloneIdentity: cloneIdentity,
                owner: "/hard-link-d",
                path: "/d",
                totalSize: 130,
                dataSize: 80
            ),
            cloneClaim(
                cloneIdentity: cloneIdentity,
                owner: "/standalone-a",
                path: "/a",
                totalSize: 110,
                dataSize: 80
            ),
        ]

        let accumulator = SharedAllocationOwnerAccumulator(claims)

        #expect(
            accumulator.duplicateAllocatedSizeByOwner == [
                "/hard-link-b": 80,
                "/hard-link-c": 80,
                "/hard-link-d": 130,
            ])
    }

    @Test
    func testStandaloneCloneGroupAccumulatesLosers() {
        let cloneIdentity = CloneIdentity(device: 1, cloneID: 99)
        let claims = (0..<10_000).map { index in
            cloneClaim(
                cloneIdentity: cloneIdentity,
                owner: "/summary",
                path: String(format: "/file-%05d", index),
                totalSize: 130,
                dataSize: 80
            )
        }

        let accumulator = SharedAllocationOwnerAccumulator(claims.reversed())

        #expect(
            accumulator.duplicateAllocatedSizeByOwner == [
                "/summary": 9_999 * 80
            ])
    }

    @Test(arguments: [Int64(80), Int64.max])
    func testStandaloneCloneMergeAssignsCorrectionsInEitherOrder(dataSize: Int64) {
        let cloneIdentity = CloneIdentity(device: 2, cloneID: 7)
        let firstClaims = [
            cloneClaim(
                cloneIdentity: cloneIdentity,
                owner: "/summary-a",
                path: "/z",
                totalSize: max(100, dataSize),
                dataSize: dataSize
            ),
            cloneClaim(
                cloneIdentity: cloneIdentity,
                owner: "/summary-a",
                path: "/y",
                totalSize: max(100, dataSize),
                dataSize: dataSize
            ),
        ]
        let secondClaims = [
            cloneClaim(
                cloneIdentity: cloneIdentity,
                owner: "/summary-b",
                path: "/a",
                totalSize: max(100, dataSize),
                dataSize: dataSize
            )
        ]
        let first = SharedAllocationOwnerAccumulator(firstClaims)
        let second = SharedAllocationOwnerAccumulator(secondClaims)

        var forward = first
        forward.merge(second)
        var reverse = second
        reverse.merge(first)

        let expected = ["/summary-a": dataSize == .max ? Int64.max : 160]
        #expect(forward.duplicateAllocatedSizeByOwner == expected)
        #expect(reverse.duplicateAllocatedSizeByOwner == expected)
    }

    private func claim(
        _ identity: FileIdentity,
        owner: String,
        path: String,
        size: Int64
    ) -> SharedAllocationClaim {
        SharedAllocationClaim(
            hardLinkIdentity: identity,
            cloneIdentity: nil,
            ownerNodeID: owner,
            path: path,
            allocatedSize: size,
            cloneAllocatedSize: 0
        )
    }

    private func cloneClaim(
        hardLinkIdentity: FileIdentity? = nil,
        cloneIdentity: CloneIdentity,
        owner: String,
        path: String? = nil,
        totalSize: Int64,
        dataSize: Int64
    ) -> SharedAllocationClaim {
        SharedAllocationClaim(
            hardLinkIdentity: hardLinkIdentity,
            cloneIdentity: cloneIdentity,
            ownerNodeID: owner,
            path: path ?? owner,
            allocatedSize: totalSize,
            cloneAllocatedSize: dataSize
        )
    }
}

extension SharedAllocationOwnerAccumulator {
    init(_ claims: some Sequence<SharedAllocationClaim>) {
        self.init()
        for claim in claims {
            record(claim)
        }
    }
}

extension SharedAllocationOwnerAccumulator {
    nonisolated var duplicateAllocatedSizeByOwner: [String: Int64] {
        duplicateAllocatedSizeByOwner(cancellationCheck: {})
    }
}
