import 'package:fence_service/fence_service.dart';
import 'package:fence_service/mongo_local_testing.dart';
import 'package:fence_service/mongo_pool.dart';
import 'package:fixnum/fixnum.dart';
import 'package:protos_weebi/data_dummy.dart';
import 'package:protos_weebi/protos_weebi_io.dart' as pb;
import 'package:test/test.dart';

pb.Device _device({
  required String id,
  required int seconds,
  bool status = true,
}) {
  return pb.Device(
    deviceId: id,
    chainId: Dummy.chain.chainId,
    boutiqueId: Dummy.boutiqueMongo.boutiqueId,
    status: status,
    timestamp: pb.Timestamp(seconds: Int64(seconds), nanos: 0),
  );
}

pb.Chain _chainWithDevices(List<pb.Device> devices) {
  final boutique = pb.BoutiqueMongo()
    ..mergeFromMessage(Dummy.boutiqueMongo)
    ..devices.clear()
    ..devices.addAll(devices);
  return pb.Chain(
    chainId: Dummy.chain.chainId,
    firmId: Dummy.firm.firmId,
    name: 'chain',
    boutiques: [boutique],
  );
}

void main() async {
  final MongoDbPoolService poolService =
      TestHelper.poolForDatabase('is_a_device_in_chain_test');
  await poolService.initialize();

  late FenceService fenceService;

  Future<void> replaceChain(pb.Chain chain) async {
    final db = await poolService.acquire();
    try {
      await db.collection(FenceService.boutiqueCollectionName).deleteMany({});
      await db
          .collection(FenceService.boutiqueCollectionName)
          .insertOne(chain.toProto3Json() as Map<String, dynamic>);
    } finally {
      poolService.release(db);
    }
  }

  setUpAll(() async {
    fenceService = FenceService(
      poolService,
      isMock: true,
      userPermissionIfTest: Dummy.adminPermission,
    );
    final db = await poolService.acquire();
    try {
      await db.collection(FenceService.boutiqueCollectionName).drop();
      await db.collection(FenceService.firmCollectionName).drop();
      await db.createCollection(FenceService.boutiqueCollectionName);
      await db.createCollection(FenceService.firmCollectionName);
      await db
          .collection(FenceService.firmCollectionName)
          .insertOne(Dummy.firm.toProto3Json() as Map<String, dynamic>);
    } finally {
      poolService.release(db);
    }
  });

  tearDownAll(() async {
    final db = await poolService.acquire();
    try {
      await db.collection(FenceService.boutiqueCollectionName).drop();
      await db.collection(FenceService.firmCollectionName).drop();
    } finally {
      poolService.release(db);
    }
  });

  test('empty deviceId: true when any active device exists', () async {
    await replaceChain(_chainWithDevices([
      _device(id: 'only', seconds: 10),
    ]));
    final response = await fenceService.isADeviceInChain(
      null,
      pb.ReadDevicesRequest(chainId: Dummy.chain.chainId),
    );
    expect(response.isADevice, isTrue);
  });

  test('empty deviceId: false when chain has no active devices', () async {
    await replaceChain(_chainWithDevices([
      _device(id: 'off', seconds: 10, status: false),
    ]));
    final response = await fenceService.isADeviceInChain(
      null,
      pb.ReadDevicesRequest(chainId: Dummy.chain.chainId),
    );
    expect(response.isADevice, isFalse);
  });

  test('deviceId set: only this device → false (push)', () async {
    await replaceChain(_chainWithDevices([
      _device(id: 'self', seconds: 10),
    ]));
    final response = await fenceService.isADeviceInChain(
      null,
      pb.ReadDevicesRequest(chainId: Dummy.chain.chainId, deviceId: 'self'),
    );
    expect(response.isADevice, isFalse);
  });

  test('deviceId set: earlier active device → true (pull)', () async {
    await replaceChain(_chainWithDevices([
      _device(id: 'first', seconds: 5),
      _device(id: 'second', seconds: 20),
    ]));
    final response = await fenceService.isADeviceInChain(
      null,
      pb.ReadDevicesRequest(chainId: Dummy.chain.chainId, deviceId: 'second'),
    );
    expect(response.isADevice, isTrue);
  });

  test('deviceId set: later active device only → false (push)', () async {
    await replaceChain(_chainWithDevices([
      _device(id: 'first', seconds: 5),
      _device(id: 'second', seconds: 20),
    ]));
    final response = await fenceService.isADeviceInChain(
      null,
      pb.ReadDevicesRequest(chainId: Dummy.chain.chainId, deviceId: 'first'),
    );
    expect(response.isADevice, isFalse);
  });

  test('deviceId set: inactive earlier device ignored → false (push)', () async {
    await replaceChain(_chainWithDevices([
      _device(id: 'old', seconds: 1, status: false),
      _device(id: 'self', seconds: 10),
    ]));
    final response = await fenceService.isADeviceInChain(
      null,
      pb.ReadDevicesRequest(chainId: Dummy.chain.chainId, deviceId: 'self'),
    );
    expect(response.isADevice, isFalse);
  });

  test('deviceId missing with other devices → true (pull)', () async {
    await replaceChain(_chainWithDevices([
      _device(id: 'other', seconds: 10),
    ]));
    final response = await fenceService.isADeviceInChain(
      null,
      pb.ReadDevicesRequest(chainId: Dummy.chain.chainId, deviceId: 'unknown'),
    );
    expect(response.isADevice, isTrue);
  });

  test('deviceId missing with empty chain → false (push)', () async {
    await replaceChain(_chainWithDevices(const []));
    final response = await fenceService.isADeviceInChain(
      null,
      pb.ReadDevicesRequest(chainId: Dummy.chain.chainId, deviceId: 'unknown'),
    );
    expect(response.isADevice, isFalse);
  });
}
