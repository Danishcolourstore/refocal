import 'package:flutter/material.dart';
import 'retouch_page.dart';
import 'upscale_page.dart';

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
    home:const RefineWorkspace(),
  );
}

class RefineWorkspace extends StatefulWidget {
  const RefineWorkspace({super.key});
  @override
  State<RefineWorkspace> createState()=>_RefineWorkspaceState();
}
class _RefineWorkspaceState extends State<RefineWorkspace> {
  int _index=0;
  @override
  Widget build(BuildContext context)=>Scaffold(
    body:IndexedStack(index:_index,children:const [UpscalePage(),RetouchPage()]),
    bottomNavigationBar:NavigationBar(selectedIndex:_index,onDestinationSelected:(i)=>setState(()=>_index=i),destinations:const [
      NavigationDestination(icon:Icon(Icons.auto_awesome_outlined),label:'Enhance'),
      NavigationDestination(icon:Icon(Icons.tune),label:'Retouch'),
    ]),
  );
}
