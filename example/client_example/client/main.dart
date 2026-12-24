import 'lib/client.dart';

void main(List<String> args) async {
  final client = SpryClient();
  try {
    final user = await client.users.byId(params: .new(id: '1'));
    print(user.toJson());
  } finally {
    await client.oxy.close();
  }
}
