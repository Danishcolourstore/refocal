import 'package:flutter/material.dart';
import 'retouch_page.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  PaintingBinding.instance.imageCache.maximumSizeBytes=48<<20;
  runApp(const RefineBeta());
}

class RefineBeta extends StatelessWidget {
  const RefineBeta({super.key});
  @override
  Widget build(BuildContext context)=>MaterialApp(
    title:'REFINE',
    debugShowCheckedModeBanner:false,
    theme:ThemeData(
      brightness:Brightness.dark,
      colorScheme:ColorScheme.fromSeed(seedColor:const Color(0xFFD4C6AD),brightness:Brightness.dark,surface:const Color(0xFF171717),onSurface:const Color(0xFFF1EDE5),primary:const Color(0xFFD4C6AD),onPrimary:const Color(0xFF171717)),
      scaffoldBackgroundColor:const Color(0xFF101010),
      appBarTheme:const AppBarTheme(backgroundColor:Color(0xFF171717),foregroundColor:Color(0xFFF1EDE5),surfaceTintColor:Colors.transparent),
    ),
    home:const RetouchPage(),
  );
}
