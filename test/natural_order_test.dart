import 'package:flutter_test/flutter_test.dart';
import 'package:pulsesync_mobile/natural_order.dart';

void main() {
  List<String> sorted(List<String> names) => [...names]..sort(compareNatural);

  test('numbers sort by value', () {
    expect(
      sorted([
        'Simulated patient 101',
        'Simulated patient 13',
        'Simulated patient 1',
        'Simulated patient 5',
      ]),
      [
        'Simulated patient 1',
        'Simulated patient 5',
        'Simulated patient 13',
        'Simulated patient 101',
      ],
    );
  });

  test('ward names with zero-padded numbers keep their order', () {
    expect(sorted(['sim-ward-10', 'sim-ward-02', 'sim-ward-01']), [
      'sim-ward-01',
      'sim-ward-02',
      'sim-ward-10',
    ]);
  });

  test('text without numbers sorts as before', () {
    expect(sorted(['Cy', 'Al', 'Bea']), ['Al', 'Bea', 'Cy']);
  });

  test('a prefix sorts first', () {
    expect(sorted(['Bed 1a', 'Bed 1']), ['Bed 1', 'Bed 1a']);
    expect(sorted(['Bed 12', 'Bed']), ['Bed', 'Bed 12']);
  });

  test('numbers longer than an int still compare', () {
    expect(
      compareNatural('n 99999999999999999999', 'n 100000000000000000000'),
      lessThan(0),
    );
  });

  test('equal values written differently still order totally', () {
    expect(compareNatural('p 01', 'p 1'), isNot(0));
    expect(compareNatural('p 01', 'p 1'), -compareNatural('p 1', 'p 01'));
    expect(compareNatural('p 1', 'p 1'), 0);
  });
}
