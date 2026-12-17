import 'dart:io';

import 'package:aves/services/parallel_download.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('downloads a large file with parallel range requests', () async {
    final data = List<int>.generate(2 * 1024 * 1024, (index) => index & 0xff);
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final ranges = <String>[];
    addTearDown(server.close);
    server.listen((request) async {
      final range = request.headers.value(HttpHeaders.rangeHeader);
      if (range != null) {
        ranges.add(range);
        final match = RegExp(r'^bytes=(\d+)-(\d+)$').firstMatch(range)!;
        final start = int.parse(match.group(1)!);
        final end = int.parse(match.group(2)!);
        request.response.statusCode = HttpStatus.partialContent;
        request.response.headers.set(
          HttpHeaders.contentRangeHeader,
          'bytes $start-$end/${data.length}',
        );
        request.response.headers.contentLength = end - start + 1;
        request.response.add(data.sublist(start, end + 1));
      } else {
        request.response.headers.contentLength = data.length;
        request.response.add(data);
      }
      await request.response.close();
    });

    final temp = await Directory.systemTemp.createTemp(
      'aves_parallel_download_',
    );
    addTearDown(() => temp.delete(recursive: true));
    final dest = File('${temp.path}/model.onnx');
    final progress = <double>[];

    await ParallelDownload.fetch(
      uri: Uri.parse('http://${server.address.address}:${server.port}/model'),
      dest: dest,
      expectedBytes: data.length,
      onProgress: progress.add,
    );

    expect(dest.lengthSync(), data.length);
    expect(dest.readAsBytesSync(), data);
    expect(ranges.length, greaterThanOrEqualTo(5));
    expect(progress.last, 1.0);
    expect(Directory('${dest.path}.part.chunks').existsSync(), isFalse);
  });

  test(
    'falls back to one stream for a server ignoring range requests',
    () async {
      final data = List<int>.generate(256 * 1024, (index) => index & 0xff);
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(server.close);
      server.listen((request) async {
        request.response.headers.contentLength = data.length;
        request.response.add(data);
        await request.response.close();
      });

      final temp = await Directory.systemTemp.createTemp(
        'aves_sequential_download_',
      );
      addTearDown(() => temp.delete(recursive: true));
      final dest = File('${temp.path}/selected_tags.csv');

      await ParallelDownload.fetch(
        uri: Uri.parse('http://${server.address.address}:${server.port}/tags'),
        dest: dest,
        expectedBytes: data.length,
        onProgress: (_) {},
      );

      expect(dest.readAsBytesSync(), data);
    },
  );
}
