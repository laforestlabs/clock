import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

const _links = OptionalMethodChannel('com.example.mirror_designer/links');

/// All destinations are public source or licence pages. Opening a credit
/// needs neither the search term nor the coordinates used to get the data.
class _CreditLink extends StatelessWidget {
  const _CreditLink(this.label, this.url, {this.padding = EdgeInsets.zero});

  final String label;
  final String url;
  final EdgeInsets padding;

  Future<void> _open(BuildContext context) async {
    final opened = await _links.invokeMethod<bool>('openHttps', url);
    if (opened == true || !context.mounted) return;
    // The location picker can itself be in a dialog. Keep the failure and a
    // copyable address in front of that dialog, not underneath its barrier.
    await showDialog<void>(
      context: context,
      builder: (context) => AlertDialog(
        scrollable: true,
        title: const Text('Could not open this link'),
        content: SelectableText(url),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: const Text('Close'),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Semantics(
      link: true,
      child: InkWell(
        onTap: () => _open(context),
        child: Padding(
          padding: padding,
          child: Text(
            label,
            style: theme.textTheme.bodySmall?.copyWith(
              color: theme.colorScheme.primary,
              decoration: TextDecoration.underline,
              decorationColor: theme.colorScheme.primary,
            ),
          ),
        ),
      ),
    );
  }
}

const _openMeteo = WidgetSpan(
  alignment: PlaceholderAlignment.middle,
  child: _CreditLink('Open-Meteo', 'https://open-meteo.com/'),
);
const _licence = WidgetSpan(
  alignment: PlaceholderAlignment.middle,
  child: _CreditLink('CC BY 4.0', 'https://creativecommons.org/licenses/by/4.0/'),
);

/// Credit for the lookup results, not for coordinates the phone supplied.
class LocationDataCredits extends StatelessWidget {
  const LocationDataCredits({super.key});

  @override
  Widget build(BuildContext context) => Text.rich(
        const TextSpan(children: <InlineSpan>[
          TextSpan(text: 'Place search and time zones: '),
          _openMeteo,
          TextSpan(text: '. Place names: '),
          WidgetSpan(
            alignment: PlaceholderAlignment.middle,
            child: _CreditLink('GeoNames', 'https://www.geonames.org/'),
          ),
          TextSpan(text: '. Data licence: '),
          _licence,
          TextSpan(text: '.'),
        ]),
        style: Theme.of(context).textTheme.bodySmall,
      );
}

/// Sources for weather and air widgets on a physical mirror's smart clock.
/// The frame identifies its mode but not which widgets its layout contains.
class ClockDataCredits extends StatelessWidget {
  const ClockDataCredits({super.key});

  @override
  Widget build(BuildContext context) => Text.rich(
        const TextSpan(children: <InlineSpan>[
          TextSpan(text: 'Weather and air quality via '),
          _openMeteo,
          TextSpan(text: ' ('),
          _licence,
          TextSpan(text: '). Air forecasts: Copernicus '),
          WidgetSpan(
            alignment: PlaceholderAlignment.middle,
            child: _CreditLink('CAMS global',
                'https://ads.atmosphere.copernicus.eu/datasets/cams-global-atmospheric-composition-forecasts'),
          ),
          TextSpan(text: ' and '),
          WidgetSpan(
            alignment: PlaceholderAlignment.middle,
            child: _CreditLink('CAMS European ENSEMBLE',
                'https://ads.atmosphere.copernicus.eu/datasets/cams-europe-air-quality-forecasts'),
          ),
          TextSpan(text: '.'),
        ]),
        style: Theme.of(context).textTheme.bodySmall,
      );
}

/// An always-visible credit with its own contrast against any map tile.
class OpenStreetMapCredit extends StatelessWidget {
  const OpenStreetMapCredit({super.key});

  @override
  Widget build(BuildContext context) => Material(
        color: Theme.of(context).colorScheme.surface,
        child: const _CreditLink(
          '© OpenStreetMap contributors',
          'https://www.openstreetmap.org/copyright',
          padding: EdgeInsets.symmetric(horizontal: 8, vertical: 16),
        ),
      );
}
