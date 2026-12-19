import Testing
@testable import MongoRPC

@Suite("Value conversion")
struct ValueConversionTests {
    @Test func nullRoundTrips() {
        let v = Mongorpc_V1_Value.from(nil)
        #expect(v.toAny() == nil)
    }

    @Test func scalarsRoundTrip() {
        #expect(Mongorpc_V1_Value.from(true).toAny() as? Bool == true)
        #expect(Mongorpc_V1_Value.from(42).toAny() as? Int == 42)
        #expect(Mongorpc_V1_Value.from(3.5).toAny() as? Double == 3.5)
        #expect(Mongorpc_V1_Value.from("hello").toAny() as? String == "hello")
    }

    @Test func arraysAndMapsRoundTrip() {
        let arr = Mongorpc_V1_Value.from([1, 2, 3]).toAny() as? [Any?]
        #expect(arr?.compactMap { $0 as? Int } == [1, 2, 3])

        let map = Mongorpc_V1_Value.from(["a": "b"]).toAny() as? [String: Any?]
        #expect(map?["a"] as? String == "b")
    }
}

@Suite("Document conversion")
struct DocumentConversionTests {
    @Test func idIsMappedToObjectId() {
        let doc = Mongorpc_V1_Document.from([
            "_id": "65a1b2c3d4e5f60718293a4b",
            "name": "Alice",
        ])
        #expect(doc.id.hex == "65a1b2c3d4e5f60718293a4b")
        #expect(doc.fields["_id"] == nil)

        let dict = doc.toDict()
        #expect(dict["_id"] as? String == "65a1b2c3d4e5f60718293a4b")
        #expect(dict["name"] as? String == "Alice")
    }
}
