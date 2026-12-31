import Foundation
import ObjectiveC.runtime
import Testing
@testable import Library

private final class KVCSocket: NSObject {
    @objc var fileDescriptor: Int32 = 42
}

private final class KVCFixture: NSObject {
    @objc var socket: KVCSocket?
    // Stored Swift property without @objc has an empty ObjC type encoding
    // and is NOT KVC-accessible; SafeKVC must return nil instead of trapping.
    var nonObjCProperty: NSString = "swift-only"
}

private enum RuntimeObjCClassFixtures {
    static let maskedIvarClass: NSObject.Type = {
        let name = "ProxyCatSafeKVCMaskedIvarFixture"
        if let existing = objc_getClass(name) as? NSObject.Type {
            return existing
        }
        let cls: AnyClass = objc_allocateClassPair(NSObject.self, name, 0)!
        _ = class_addIvar(
            cls,
            "_secretFD",
            MemoryLayout<Int32>.size,
            UInt8(MemoryLayout<Int32>.alignment.trailingZeroBitCount),
            "i"
        )
        let classForCoderBlock: @convention(block) (AnyObject) -> AnyClass = { _ in NSObject.self }
        class_addMethod(
            cls,
            NSSelectorFromString("classForCoder"),
            imp_implementationWithBlock(classForCoderBlock),
            "#@:"
        )
        objc_registerClassPair(cls)
        return cls as! NSObject.Type
    }()

    static let maskedNoDirectIvarClass: NSObject.Type = {
        let name = "ProxyCatSafeKVCMaskedDeniedIvarFixture"
        if let existing = objc_getClass(name) as? NSObject.Type {
            return existing
        }
        let cls: AnyClass = objc_allocateClassPair(NSObject.self, name, 0)!
        _ = class_addIvar(
            cls,
            "_secretFD",
            MemoryLayout<Int32>.size,
            UInt8(MemoryLayout<Int32>.alignment.trailingZeroBitCount),
            "i"
        )
        let classForCoderBlock: @convention(block) (AnyObject) -> AnyClass = { _ in NSObject.self }
        class_addMethod(
            cls,
            NSSelectorFromString("classForCoder"),
            imp_implementationWithBlock(classForCoderBlock),
            "#@:"
        )
        if let metaClass = object_getClass(cls) {
            let denyBlock: @convention(block) (AnyObject) -> Bool = { _ in false }
            class_addMethod(
                metaClass,
                NSSelectorFromString("accessInstanceVariablesDirectly"),
                imp_implementationWithBlock(denyBlock),
                "B@:"
            )
        }
        objc_registerClassPair(cls)
        return cls as! NSObject.Type
    }()
}

@Suite struct SafeKVCTests {
    @Test func resolvesNestedProperty() {
        let fixture = KVCFixture()
        fixture.socket = KVCSocket()

        let value = SafeKVC.value(forKeyPath: "socket.fileDescriptor", on: fixture)

        #expect((value as? NSNumber)?.int32Value == 42)
    }

    @Test func missingTopLevelKeyReturnsNilInsteadOfTrapping() {
        #expect(SafeKVC.value(forKeyPath: "missing.fileDescriptor", on: KVCFixture()) == nil)
    }

    @Test func missingNestedKeyReturnsNilInsteadOfTrapping() {
        let fixture = KVCFixture()
        fixture.socket = KVCSocket()

        #expect(SafeKVC.value(forKeyPath: "socket.missing", on: fixture) == nil)
    }

    @Test func nilIntermediateValueReturnsNil() {
        #expect(SafeKVC.value(forKeyPath: "socket.fileDescriptor", on: KVCFixture()) == nil)
    }

    @Test(arguments: ["", ".", "socket.", ".socket", "socket..fileDescriptor"])
    func emptyOrMalformedKeyPathReturnsNil(_ keyPath: String) {
        let fixture = KVCFixture()
        fixture.socket = KVCSocket()

        #expect(SafeKVC.value(forKeyPath: keyPath, on: fixture) == nil)
    }

    @Test func resolvesRuntimeClassIvarEvenWhenClassForCoderLies() {
        let instance = RuntimeObjCClassFixtures.maskedIvarClass.init()
        instance.setValue(NSNumber(value: 77), forKey: "secretFD")
        #expect(instance.classForCoder === NSObject.self)

        let value = SafeKVC.value(forKeyPath: "secretFD", on: instance)
        #expect((value as? NSNumber)?.int32Value == 77)
    }

    @Test func respectsRuntimeAccessInstanceVariablesDirectlyEvenWhenClassForCoderAllowsIt() {
        let instance = RuntimeObjCClassFixtures.maskedNoDirectIvarClass.init()
        let coderAllows = instance.classForCoder.accessInstanceVariablesDirectly
        #expect(coderAllows == true)
        #expect(!type(of: instance).accessInstanceVariablesDirectly)

        #expect(!SafeKVC.isResolvable("secretFD", on: instance))
        #expect(SafeKVC.value(forKeyPath: "secretFD", on: instance) == nil)
    }

    @Test func skipsNonObjCSwiftStoredPropertyWithoutTrapping() {
        let fixture = KVCFixture()
        #expect(!SafeKVC.isResolvable("nonObjCProperty", on: fixture))
        #expect(SafeKVC.value(forKeyPath: "nonObjCProperty", on: fixture) == nil)
    }
}
