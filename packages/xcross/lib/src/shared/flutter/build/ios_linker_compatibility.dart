import 'package:meta/meta.dart';

/// Swift driver arguments needed when linking Objective-C plugin packages.
///
/// `-ObjC` loads archive members that define Objective-C categories. The lld
/// compatibility flags retain those category and stub symbols when linking on
/// cross hosts. LLD 23.1.4 crashes (access violation) when it writes relative
/// method lists for MLKitTextRecognitionCommon 6.0.0 (2026-12-23); without
/// them the method lists are only a little larger.
@internal
const List<String> objectiveCLinkerSwiftDriverArguments = [
  '-Xswiftc',
  '-Xlinker',
  '-Xswiftc',
  '-ObjC',
  '-Xswiftc',
  '-Xlinker',
  '-Xswiftc',
  '-no_objc_category_merging',
  '-Xswiftc',
  '-Xlinker',
  '-Xswiftc',
  '-no_objc_relative_method_lists',
];

@internal
const List<String> objectiveCSmallStubSwiftDriverArguments = [
  '-Xswiftc',
  '-Xlinker',
  '-Xswiftc',
  '-objc_stubs_small',
];
