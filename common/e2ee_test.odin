package common

import "core:crypto/_mlkem"
import "core:crypto/chacha20poly1305"
import crypto_hash "core:crypto/hash"
import "core:crypto/mlkem"
import "core:crypto/sha2"
import "core:crypto/x25519"
import "core:encoding/cbor"
import "core:encoding/endian"
import "core:fmt"
import "core:strings"
import "core:testing"
import "core:time"

// Known-answer vectors from dev/tools/e2ee-vectors.py, an independent implementation of the
// layouts in common/e2ee.odin with Python's `cryptography` package (OpenSSL) and a hand-written
// HChaCha20 checked against draft-irtf-cfrg-xchacha-03. Every input is SHA-256 of a label, so
// the script and these tests derive the same keys. Rerun the script after any change to a
// layout, a domain string or an HKDF label, and paste its output here.

@(private = "file")
KAT_SERVER_PUBLIC :: "bbf324b19315c060c0eeda3cfd001a3c80d529e2dfb89fadc5156a993b996cc6"
@(private = "file")
KAT_ALICE_PUBLIC :: "5b371a06b0c9f8eff82e469f49f4b411a66b81d55c3469ac3b305f4152719245"
@(private = "file")
KAT_ALICE_ENCRYPTION_PUBLIC ::
	"c7a2b97b9de9491f5c9891922932e1854793e120d1eceb5a3564381aa8e5f146"
@(private = "file")
KAT_BUNDLE_SIGNATURE ::
	"babf0fd1dbcfda55c445f42c42aff6f645066589f7f08cc3790bffa84dd76a3ae6a063632f136c6f" +
	"518c1d94b151c2eeb0d0d8b983b977b3f447c4224f4ca50f"
@(private = "file")
KAT_BUNDLE_V2_SIGNATURE ::
	"5121bd8b8ddaba9f4dced7d63d328a76fc0a124d17d154bdd120d900ffadb295b6eb40e5aee72712" +
	"09915ec199d4912ac0bbc9f263fdd39af864e77c965c7f0e"
@(private = "file")
KAT_BUNDLE_DIGEST :: "0c0041f10acbc9e1e1664f251aee86352fddc6810c7369d1dfd32b3300f97802"
@(private = "file")
KAT_DM_WRAP_KEY_BOB :: "ecf0398ad96dcad834afbbfae867a27f12595b8686a9066b6d67dc13c2a88a38"
@(private = "file")
KAT_DM_ENVELOPE ::
	"0101062fe0eebf28d45d0af141abcc9db1a49a0ef7c7feb2977414a396878cdacb02020007000000" +
	"000000003e3f004efda10d357a7c29360781c0b32c786244a86f03aefeb502b45a604bcfb2d38dde" +
	"ca0c18c15c5dca36142e01aa0900000000000000fd147000b9adc7c0c587be8b5840235da522a895" +
	"6696e4a0aa8c32616348b67946cb937fd13d6a739b4abece75de7d803f4c811cb20e556e455b6fd1" +
	"50cd143d86ba184f111029af100100001be7a7db0babf078b65febdd112906756b7be1faf7cdcfb6" +
	"6035ad33022d49ea3768877d9e51a8409bdf9caf93524b5d9e6d1f725677cfcebeefd3d4b939af90" +
	"3217292a8619f40cf8988d2ed232b71156a8bd151aee9966e772349aa5e8223902e968f6ee957583" +
	"8c21e7fa60740cd7e46b285de0eaa2e5379f5033a0e1fa69d76655d6a428ee94e8a7c85528e82b84" +
	"6a5dcac8115e7f91e78032e5024c6e7cc3b248a787bb9cbd9a8dcf772579f53a95f6c00c7c4b1aa1" +
	"45bd44de87a0ae741be4550441065e9f062763857f21c1bc0730b1ae3577a0cc75ee232ccd373eef" +
	"5147ec06e555a3a80ea1c1600666a2c67b7c2ca2643b95318e2b055d14c1460a2a34d1a6bd709524" +
	"77baff70ef7fb5dd208e334e4fa706f37b6241c173320ed6450d7d607c8bab0ade1cc365b5dc353d" +
	"70e04c111d6f0441c7ad2c0b0dedc2d993778be7af26eb3875dd33d5175dac0a"
@(private = "file")
KAT_KEM_PUBLIC_BOB_SHA256 :: "0e7ab9d2f8e6d3fe4d1332fc96a656fa98affd2987ad652841b3585e834726ad"
@(private = "file")
KAT_DM_V2_WRAP_KEY_BOB :: "ce38f414976f014e3580572d6b8ab29352f625f72fbfe06662a2ab3ab06ac273"
@(private = "file")
KAT_DM_V2_ENVELOPE ::
	"02010159da232fa12f08c357c7f49fd65f57bae8a3e3bf6c1c81de23fcb42aee5fec040200070000" +
	"000000000085656ab40b0800e2559a5150d087cc035fc3b0322a17c0bb949594c1d63630e9090000" +
	"0000000000475f0108040850c0a946f68feabe2a253597f50cdf88973d969c99ac6a0e9ef1c339a4" +
	"71803e149bcd2048a673c1adfa085556b980ce3c861001000096cb4ab86b924a8f90c3a1675bc950" +
	"bcdc95d6b861ff0855053241ce35e460886b7ecff96dab416607b97ee1ee640e94de2ca870985ce3" +
	"a0167684793da5abc0c8e918e6ddfdc525eae29714f155935d214ab90012749d47dd2380785fbbae" +
	"88349d16207210bdcc42229d9c86fc39af269392836a0ceb2a33c23bbc149dbb8c822d530b52ac66" +
	"fdc2e42daa0d3c2712bf932d533530c9f20ef817555216b4cfe6ff492954abf9f40715b6a3c47114" +
	"e509c494cb29dbd18fe91350d24423ca2fa400137865cd90ff89e70572cfd8acaa7c2bb43b2c3790" +
	"a0a8fd8b835edb54e65494069d64f47933a4aa7c4449fd8b71681c4817d4a7d3ce39eb67d95e32e9" +
	"ff4e9e0aa397d2456c3f8be9873223037852a6b2598f276ac964806b34fe798234f7080ab07617ec" +
	"83663ca614c8168fadffb858838843ad30dfd1e1b130bca3681d7b605000a476ef623415559cb0f1" +
	"020700000000000000e6cd7ce5a3be030779fc19645e4e45b44d33652314073ce4c19d0dcdd4780e" +
	"2ea0b114d78681a953d0adc1dd01589339ef67c4b54393edc91b869dcf8d7069ef0eaedbe4675efc" +
	"eaf0d147fade1bd246ecaa2d71e4f0e57472d5f4cf816444400b4ae4f25d7677676b2fc327c1c716" +
	"8b11bf4a15cb5e8ec3764183fefd304831cedd33861b8b6fdb7c806c9ea3d316cb2b73af9ed25b32" +
	"f74fddbe1cff3a942f92fc4b0405f0b7241123e38f2ef6633140c416864a7c4e8f1ffcecef089e29" +
	"77746f283b677e0534a27d0e28ce1e21d6523777eed0f738e7d66544e4a9b989d218ec6a6702031b" +
	"d30a045cd9d0ff86127586259613305bc37763f2222f6f4426556d5907ad42c9e75df2f035697550" +
	"ccfd1d502baa00a730077b4baca202314da7234411565e609fdfb22c31dea8d1c27d22a3a72e9295" +
	"612fc3025f49589b1acdc3e92a0a6a2796b4c9282f40ddf013f73d8c3c40776270dfa572b59e8ec5" +
	"524e2d008a2e8c3f0426ebd9516494c52faf9232fce2c36033a8c9e843e8678c1ef5a5d8dde7a6fb" +
	"b0eabe09b1b9dff61c762802d8ef2a8d16a947abbe6baf1953d037aa436df892d525c5820505cf2b" +
	"4a89e6dcc864d5bce4e73ab78f4c2a83af1a7269b7a403afca2da4ab8e6a39705514e1e3d92d65f2" +
	"92d989aad3fcd82b39f49ea3b4b42524471d6892c176628d790000dcf8bc631135c914c25ab4b0c8" +
	"f63b49cd944b507f325cb49fd87d905991c6ed9a1674eea5d49f504f3bb29efb8250480e56103ea9" +
	"f95191b298b05b171e0fad74d87f71073d947d0a1e34deb3aede145097e3bee8e09c07a7961658a7" +
	"0bcadc58685aaa4ad76ccee5a97d59ee2f9ef1218a49e9e30ed0f9994732e6808a6084c3ee2ca8e3" +
	"f26f1ee06e6749b407c9549cffdd853aecbcf9a45d3ac81b816c5a9428e445257902331077047f0e" +
	"123e29bfe032ff97dd17a6e598cbaeecfa54bf5c1935dd0d48b5ccf0cc7d48f07798d31c2d441e71" +
	"62a53ae3ae1ce959e7b4c8baaa4721ec5b5e3941d35bf406f594f4dabfcc13a76b6b67514099af56" +
	"6476561839b8a670e141eb1933c77437b42cec568f5d94e461113ff2d2b1d6014cf3c25645c50ad9" +
	"78a5b85fd9a9da9234eddc64259d94e96c9e6c9d099ee7082c37b164e4ac6492bf33f4076fcb3687" +
	"1ed0c86171a57f60b1cfb319f2526472883146eb3fdb0117da6c9f434c0f02b2f9843774917b4c53" +
	"c5a86590e01107e7c3579208868deff3187ed122e7d68c7232d2b77fe1a28690b6e8d7665a57273c" +
	"49cfa1e32a5d4873c82b213154d0297eba31d9923f3832d0010a94177affccc253ded19ba1180d60" +
	"776847f17ffd1d49d6e261d51bf18ba539e460a7c443c98f2125eef2aaa7063f7de699f93cad8842" +
	"bcf9f9cc814929130fecdfec504620b7799e4af2e2c4cbb840ba830d6cce7b66a9ae4d70a061536e" +
	"36569da2554dd8304a153b079b820a7c9db6c5c58dc06ac8d9c0068e8b622cab6843a89b9605b45e" +
	"48804a3db4db93943767c22312fe7354a5491cf208b73bd0eceb29256824f54b2f1fd54b2bdeb709" +
	"854a57573791db2390e551b6da8e36235db14a0d1c273bc50e090000000000000004b2bba71e4248" +
	"de2ab3e2d938d49435695b9302b071f3aafcd29d057f10f0b1e52306cebbc0275ae01acdcd907047" +
	"6f7eda0a2cff935f9cbc7776d40f4fa4bc7dd0d8684c52a6748852ff6157118987318dbc4f59624e" +
	"17d2f69d64b623a164abf7b3cd96e5b06580d72a2d4570db7b0be7f5e96801be0a0dfdd4ba05bb0f" +
	"20d28b2ccde253cd95c4225a3d62089ad16ea307e2d8e425487b9b7b0709bca5f0927fea76e86d1d" +
	"3b9588741eeafac09168429ab1f3cc957a59d2620967389466e57c72de91eec45a89349599df5f5e" +
	"4d3b318bf23fb3809ed2b8f25c08a9c31a2300244c2aa5f71a481b35cabf47cc852e2d827b15481d" +
	"8dabb219e344d1e076ff7979976bff58ed14dfcf4bc844264301c5cf5b33ab6e761c73bac090f270" +
	"019d5ebf7266c44b41ca716a2b1bd0b95cae0b736f7227c7f3560f090cc68c616c9abdbb0c5330c2" +
	"c71f76f06fcf06685974634bf611cba3b80f4e843d2fe92a716ff4dd2cb0ec5d94cd1b9974232600" +
	"8995127efead59ef4b17c890530894161672b73827aed8dc9145a79b037d00c94f4cd316d7918136" +
	"d3e6a04c39dec21151a9813ddfa7773be5048d2d05ea0386ad576f2c76dc805111fc8b055fe3af1d" +
	"6741e981f20c17b3b69740caac519229b0620ef4b01dbcfabfadc06a4222d608e1c437346911da27" +
	"ce255bc3de8bf0e7c6bd94efeb8c04af0e80005c3f66a3fbe74419761059ca9c902dd441a5b65fdf" +
	"fe20306d5be3bed9bd981f26eb3a896a9ddbd499b05330b07f1295b68abde382bdb7df94c6f80a67" +
	"34077130fa2cd72cef6e954c34123f1ca2f15f0db1778b38054fe67a695001dca3ac1a398f194c53" +
	"7bc3b123d89f4f86ae24d49498e37b2490eced4b8198c66d5b802fcb289128847edcf5156235717e" +
	"595f8b1a170ae90b2a071115eab42e306c5216eeae2060d45871278accbb8398003e2d407accfd68" +
	"65fb056480398f7495f31beda113129849517927a219a2423c675a6b4f2cab2cff61d51f4adf711d" +
	"7a7697bd0a58052975c9e7a495f1843842a446ad3c3cc25031c9d9af55065d001e4fdb5d847d69d6" +
	"72f48f733a5c4081f367fb00c8c6f83876c3c3f21e8c23b81279491bdcb213c89b335d9cd5b24b45" +
	"d853cd6004b14c3bf2f09c534b86c10e664e40fc4692e3bb3b7d32e41cfe0affdf5bc89edb3bb242" +
	"db9d69fb99fa5520b24289367ccf404bf1a8e0bc85ac9662fd540fe6f438726acb74ee09b11c7dfd" +
	"72a0ba90efa886543e9eb0b658a8d6bcf2aff9cd54eb37bc14e57f44103e0becbc00eb37fe0e6d86" +
	"67190d0d95ae7715583e1aa41fea80eb0a88e4f2557332aeda9d800d72d7f381b6cdeb0132f6a56a" +
	"ad75118f238b259aeef3720da19e17524b22f5ef8baa87e75fc9f95c4686667b209c187de51382cc" +
	"3dc71da5acf1b747d34f0b478d1a35b161b6b016872c407bbbb1cbfce15ea06c5dd995a877e1613d" +
	"e3b48a311ffd37850e69f1245efd673d29c9dda1984f98f62a27c5c03d96637d210a57658d5e5bb9" +
	"dceea928fdc5f6f5335b32e88104a7fdb3fec91e1485f71146b80e97109dcab86b9c78d413bebaca" +
	"aa5827a253b58be8a5"
@(private = "file")
KAT_KEY_ID_ALICE :: "a5c18d91bc956dc6"
@(private = "file")
KAT_KEY_ID_BOB :: "05f351d261c76dc7"
@(private = "file")
KAT_TREE_ROOT_1 :: "08f87c7a45a56c705857022a58f114f55bdfc8d285d5431d7dbee76b4f4049e5"
@(private = "file")
KAT_TREE_ROOT_2 :: "8d43a4f6ea21240b93f821821f9ba39424ba6a24e8811c7db5f8b81f81ecb20a"
@(private = "file")
KAT_TREE_ROOT_3 :: "ea7bbc81578ffbb877c147004eec86d7d298f8b77ebe5de4c1c3e4c3d53f8dcf"
@(private = "file")
KAT_TREE_ROOT_100 :: "bbd30f82ff75830bd20b20bfc00da534af1443f418be456c4f9ea430cf199025"
@(private = "file")
KAT_TREE_ROOT_500 :: "cd0c1c2ae48e78e70ecd867ab78575a1bc789cfbf8363efa0f3c274818087177"
@(private = "file")
KAT_TREE_PATH_500_257 ::
	"d9ee06674489ba5cad6bbb3869ba3fb96b8846450fd368b3714c94c645cb5e806cb8726f5a607a5a" +
	"d38e80a48c13e1cc4ab7d63fcc263f9cdb08abf9d8f121fb36e85df562f14ca563fae20c98d84316" +
	"82591f4d21740ac3daaceb53682edacdf10baeb3070754354bbd29737c1e2fc0b9e4d42f591a7300" +
	"52e9dc3cbc9557ccfc259eb3448317e4cbdc4cee952acd086c5fe76c9fa26bcfa151d4a7afeaf8ce" +
	"90a5445a15f09905408a835996509b2ed4b6d737ab6c85dc2071fe27964fc4519c8823a905127898" +
	"dad6a0eb6a783ffdbcf9e8c312d9aecaecc1f9d3101e1c4f2edb83b35cf1e206d76b75de4c760fea" +
	"cbeac89e4cd3929a5e9cc75bc014e0f9d93bb5f39f3ebc5975402e795270a7ce3ff8b3ce42b40a65" +
	"1a4be80454e01d7d"
@(private = "file")
KAT_TREE_PATH_100_68 ::
	"fee33360fbbb7be8551289edbe7520cb9f237838041135152060fd126c691f93420825e7db67ad41" +
	"004525522637148f034114f9e3f902cc88537784b439caa5bb38e607ded4a2dde58243a7bc451f59" +
	"b965dea95c3e815b95302510ed86369f52ffe87b4690d6b09fd17107e4ce450156fd7a355cecbb03" +
	"cc6bc3437dce46d4b93228cb48fbc210ca0aeb2962d7bdca6b67199cc669c5498553b9fbbb720a39" +
	"0b066c03be04e27c4c17020b1e836877250058e232da601f5d04d38c2fec1c94ca714accc6815195" +
	"fabe45a7fedd2633933b70db6f4455f919e236c76d10bd90"
@(private = "file")
KAT_TREE_ALL_SHA256 :: "388487d496498b633499b762a8ae9d894f30376a083b58ed4b88bb9abe8f88cf"
@(private = "file")
KAT_DM_V3_ENVELOPE ::
	"0301011f0e0ef9472b432e1b04d08449391901548d56e6e73496aedefb15f6e3ac5422020021a68f" +
	"a93bede05b5383d862bcb064e8a6ba3e751df619dd58b3a93a233fa9f5382237366ae956374c8949" +
	"2fcebcfe6e841291dc33a9c0091bd960de843508ecbecc2aa5f40c55d9a2f61cf23b20c7cf1228d1" +
	"baf6eff2dd10010000c146f523ee4d5e162981d9d4ebabb7a9a8c0770c3253692abfe244afe5d74a" +
	"3b609be8e84bd071f83d68bebf8ca96647c0ff2cd4bcc4423a796b4162a0bc74d4198fcf7ce4daf0" +
	"68d0791ea57adcc6e0ca1457b6bba5301d203e941adb09f7a02f39e91e2214f83418564dbffb047a" +
	"e645c15e1bf3275db1269abee08a6aa25ebf17ea4293e3b5585942aa3be4eba3daf56d70b45c3c9d" +
	"682d88b91c95d95583670c169fdc573eb55b813a299d41f051566c08ef168c798a70152229f0c76e" +
	"97b5e2f8f0f2bd18a13ba2be0ae26994d715a5f61e860ba627ea4dabe972c46beb819d6c282637cc" +
	"15718b3af6f38a9443cc5b63be7cfb452f964b975f886a6c954a5837dcc506c562c8a727da7438b1" +
	"dc14e7a1e0805a1e3850b0be6043b53516b0385e314562a7411920b8adc345b003d921a6961cbae1" +
	"88b1eeeae95cbbbfcacfe0a3c895f5f92729b8bc277edb22030700000000000000a5c18d91bc956d" +
	"c624dcd32f52f93192c82ce2940aef9c8a9459abb7f4ab29581532bc32363506f4005d1f16aa40a1" +
	"acdf5e28c1b06f55282878c14bd74e516d63c444cbe02b541592cdb11abb361727b0efe41b1d2786" +
	"0b495adc55b36e247a426cbc2bc21c1a36a97e948b693cc1dddab0b8f09b040f4fadcfa67e103a7c" +
	"1a1e52432e24da49424696215bb4dddfc576edcb47375f1d4ab13250d3ab1073149beaf0eed80acb" +
	"0808175a7c359844989286e8795b56fc1401c18297e16825dc2c177a994ee498ba0ee108c5356f4f" +
	"92beea18ca9624da14a77f9cdc81ecdf444e5df2a5ee2ba009d13512b3707e7f9e7dd1d19a0dbd4f" +
	"385f42b5ecdb3ede7898b07707b55b631908c246251b6bac73488a9b4ab6791c8ef41d7ae9bbebcf" +
	"75d71caa39967e8b6d0fffabd741bb119d59863a3d3fe9dd28a44afc39b3f32ccf97053eabd6d918" +
	"acc6f2c671df38b637555cbc77c9fd40b70fa39520bca95fb862c94feca11a866791d92a52e6d6a9" +
	"1328a08d484f30d739ceb805a3059f816f8c84158f3c05213bfdf33eef8028e36cfe308439123d97" +
	"6e9116a87a1ea5a78946f49156a6aaf52028e9ffd86d11386faae0196d35e813f421ba2003212f78" +
	"3c67ad3efdb305154ee344d498d9b00ce1c9d4c3a1e9f1c21a3b0c843b77c65412d70f90a38dd265" +
	"8bd4a414f9a88c16d153b4e0fc60dcd9c57821ce00f418f0e9192a58b01b08f14c0b508480690ea3" +
	"6cffbcf6cd1721ba139608b1e073c8f8030dfab4bafd2698aa1f999c30f57013f15bf3d3fd5420b6" +
	"b19e8daf2c176fdccd831597575aa70570b406ffba4dae0ce7f16b2d816dde17d992565ed5d405ce" +
	"f7159e83337a05108a1e2268e6a0255d09da123ef0e7867a941cf7ba70fb95b84f8dc3723187c6fb" +
	"f6e0add83b7a8a1a766e136ecb05939f4e093bf038c52d22d791228f7a697a1a31f918ec692a9787" +
	"a2dea85dc9934bbb25ee0dd148f0ced63c95b17f71d4a041c863e9c6fc7696bc38b960502db64623" +
	"111ec6d41fc9c244b3ada2a91acc1de1878e058037d24624a2d98ffcc73eb5c40c6e37dcd1339c58" +
	"e2f25b5fa0c68c13999f664c616db258ee5cbb81a0756a93f77169febd3d2c41f0cb9f9e0c8dacc4" +
	"01cb91bb6c235f108496e767dd5d0e729612a66b24197e6f471c1e8cb73b63acd7c54b3a9974e1a5" +
	"f1e6b35ff8b9a27e6954505949fe43de4a5792f8b9ab44d47ab94953852989c24a172e248a40e08f" +
	"0ca35c6489eef417d16da1aa1421fd6b90fc1db042240c99b05c6a1d9883404aaf9d549df3eb1ec8" +
	"1434d118991f44c6022ea2ad5750ceaee98fcc623fad0e5f5b28170f7e9599ee3a1a9005442db32c" +
	"35dbcc4ea0c786b8ef0d7534088afcc9d4a817820517f14954968dcf96833998cc01b9da0c36576d" +
	"99354d2827645ecb0a019bd873500c05eda7fe63fe6d52a8a197591455623cb211a0cb8a2ccfe229" +
	"d3e442eef70fda012e9d8ca0cd67dc5ef53f9c2c279c7f3b245bc5309b9e5dd260356a455511c7ea" +
	"e595db06de925cd3d4c2d2c192f1ec5158843d2681ba69d1cff5a624de3b158d37b76e05602e8376" +
	"838f71ea846dbc9dbaf2421f6c8f78f04e090000000000000005f351d261c76dc72b18a667123f1e" +
	"f7b306094d0da66f3e534ebbbd5ad5871573dd2ee95f8572f7d1773b738ce387958ff245a4f30e97" +
	"1b6d7089c44a564c75b3029ef1a8696625ed5b6d771e4db7db949d0ec0f996d0fbfb99cca0bb12e1" +
	"c6c9ed97ee7f347f6f73e3a27a2902017fd9dc8e738b683ce40b8fd2c548c41fa40238e7a0681780" +
	"330388c8da10bb49a5282fdc9b10df9a4ef023aae46967ea2c85bb8f206fcc273f81044b035f4912" +
	"05939b3c4738636e64c54021d510e2f70e481d2a664ee6f955d9d8e26971ba64663fc398eaf39e16" +
	"4261f24f095854076849d81ee54e075113b113c6f0662ff6fff503c548d1210063ac97ad350a6925" +
	"c8d8721f050e9aeae1f3ba07e24d18f57098e6d571c45e2507b4551235eb4b1b1ed2688181e84fc1" +
	"c8c25ed5a799f70d036a34af9e086bf89a9e13493fb44d9b3a415c0534abaa8dc28544835af49a2d" +
	"c9e5f294d6c7f9a6f3e2f4d840b114a105786262e5479623fee5b2ecc81f8c7797a8f6d110eb7899" +
	"690061a538b9dcddec18cc3bdf342a5fb5c64273459de3bd17e12857e631a8cba6cf1e2ff8451822" +
	"dc5a77ec92ae962641195e8aa868e77a94bd09a9b3e8155f2b186a4738207700ec5244c4c56209d7" +
	"24d6713f053ad541b38fc5d85bb52cdf589cfb1a9b59be48f08d240b0f0b7cfcd71d5e62c0d29306" +
	"b04b771c4d70605e38120cfa59f61fa6fd2598f5413ca4ad22d550bfd73c1cc542265a9c16c07aa3" +
	"da71a057188e820659f1a4848fbe2e3455ea38269bd55bf5eacf7167b8ff38d1b4a33d9e43425ae8" +
	"cf6f4bfc3c691ffd02e05113d7397de0dff7ba432b1d66201987423da8c44f58d983221f5839bb17" +
	"80c2f209d395ed17b8b553a730b4b674ad2e1c2f01a6157c8eb124be2059cdaf2ecd2146e9bcddc9" +
	"8e9fc7085f766c7331ac392a16962d0007c19e0254839d24d6c615885d37e6726f9839a1a4fcce46" +
	"25c1ca93a62ec7d6363444545551ea2b3e940db55a1f56a0e86aa93a1dc818ff16b02177ef87a35c" +
	"a22b164815e5464c3f7423852606ae0594aca455719d2822b162081cd4f28b99121746644f0be2a2" +
	"18ea26c8f92b9a421d240d8d32d1182ef728ffaf1255749715ed91eb7d303527615d48276eb77ef4" +
	"27a218d90747c248de4dea4ba9da09f864aee631e8496f879247a02a83127c3f8e80e82cc0b7f88a" +
	"6db955bd842ac180b6efd4c9ce5fdbbf2b8cfe0bb25522598f2a84ec033f4435086ab2c9bef2bfa4" +
	"ba83542f935dd78481b520794a1bc16c3b687f9834165f339100da6c661b8999df78fcdd8f32014d" +
	"157e8df914e4aee2852b4d216ed6445fc40ee1d7a52168cb308a131aac36c4b6e2fc9a7509a6479a" +
	"9f4141b160f30df07efa1e26c6e7918e1f07f25b1097dd71cce37c9793e3018d943c005f26b6a6f9" +
	"1c1a31776b59633c3c8accf6aab978986bb58a3b480e2fb67f84f7997ac973a0170b71c353c92496" +
	"c3611fe991bba89d5bcec88298f950cbeb3ad84062ca1cd7211dc17fc6b8524b5526185d4609b8eb" +
	"efa5a30174c1291a840672bdd68979fb04cfd035d68cb3d926f5963926cfe6e1b41c9d463d41b089" +
	"0b45040f660d8c8c8a"
@(private = "file")
KAT_DM_V3_KEY_COMMITMENT :: "382237366ae956374c89492fcebcfe6e841291dc33a9c0091bd960de843508ec"
@(private = "file")
KAT_CHAIN_KEY_1 :: "56c6c28fa4c40d5544b238975d00641a8b4143f30b04c2ddd79a9613820d97dd"
@(private = "file")
KAT_CHAIN_MESSAGE_KEY_0 :: "8c1fd106a8833eb19bced9f5bd7c7bb26f72f9b0c6301e162ca8b2dc81440944"
@(private = "file")
KAT_CHAIN_MESSAGE_KEY_1 :: "53f06ed2cd0262b77fe09d3fc13da8933d82d9e2fe6145c23764b2aca67ab222"
@(private = "file")
KAT_CHAIN_MESSAGE_KEY_5 :: "c4d371baa7e0602e0810e59c2e262508c91f2e9aef62f676791e0a113a2ad915"
@(private = "file")
KAT_CHAIN_MESSAGE_KEY_999 :: "cac7222ae163614f0b3a67e63ae0874b776d88f5ee3b0f259c796548d855238b"
@(private = "file")
KAT_ROOM_MESSAGE ::
	"0103000000000000009896c8d6960bef7816ab5b42c5bc9427050000007724d82d05f8759620fd8d" +
	"4e7857a32369d66aa3f35e95d010010000c588ab855607a2b2c134f6893ddd0d13ee68532f7c7510" +
	"b46614361d68aea7d3717f2ac31502d4e00e24693df35cc7f55919b1ca6aa58eabc0b527c7c97872" +
	"aa081d07e9d0cf9d957e71352f836e788ff03c9741709cca25160ac6749556bd3c749fe88c345e2b" +
	"83d192f9b7ac5d43284ba305eb2f21bd7e369824a1417301f1e552361aabb45bf776e2b88a96e895" +
	"a2f314dbb104944e135b2af9a22e9c64d0974cdcfd50ec3a9de09e57d8bf83bb237804ca0fc81bc4" +
	"5a40c48ae654813860490b41c9716c3e65142d9b3724529bbef14fdcf1580dcff211d9a2ae49a7c5" +
	"4b47781c3170da763558f175dfb8ad0e734527241558dcdcc9904d36d2eeafad6772a1b24cfcc1a2" +
	"8ff0aa06bbfe3907f6b8e6ee852644d98e4ece67d2eed7685beca1b1b2178a0a922a11bb97faba2d" +
	"5e50c0e1be4a0e90dc12f9d8e403bf690fe39dfde7333f2f1dc78396e0ad06a900"
@(private = "file")
KAT_ROOM_MESSAGE_V2 ::
	"0203000000000000009896c8d6960bef7816ab5b42c5bc942705000000daab49b8d0b30f1af3bfb6" +
	"86fbba5a480ceafdc550daae901733789247042e5c7724d82d05f8759620fd8d4e7857a32369d66a" +
	"a3f35e95d010010000c588ab855607a2b2c134f6893ddd0d13ee68532f7c7510b46614361d68aea7" +
	"d3717f2ac31502d4e00e24693df35cc7f55919b1ca6aa58eabc0b527c7c97872aa081d07e9d0cf9d" +
	"957e71352f836e788ff03c9741709cca25160ac6749556bd3c749fe88c345e2b83d192f9b7ac5d43" +
	"284ba305eb2f21bd7e369824a1417301f1e552361aabb45bf776e2b88a96e895a2f314dbb104944e" +
	"135b2af9a22e9c64d0974cdcfd50ec3a9de09e57d8bf83bb237804ca0fc81bc45a40c48ae6548138" +
	"60490b41c9716c3e65142d9b3724529bbef14fdcf1580dcff211d9a2ae49a7c54b47781c3170da76" +
	"3558f175dfb8ad0e734527241558dcdcc9904d36d2eeafad6772a1b24cfcc1a28ff0aa06bbfe3907" +
	"f67549ee1d26c774f9a6a05ec5bf5a7b665e4a86b3e1dfdcc5593d2b34db5cf72c67667d9259f10f" +
	"8790f11b92f49d71a3a1cabd311a528772d9de5b90bee6ad0c"
@(private = "file")
KAT_ROOM_LOG_CREATE ::
	"012a0000000000000001000000000000000000000000000000000000000000000000000000000000" +
	"0000000000000000000107000000000000005b371a06b0c9f8eff82e469f49f4b411a66b81d55c34" +
	"69ac3b305f415271924507000000000000005b371a06b0c9f8eff82e469f49f4b411a66b81d55c34" +
	"69ac3b305f4152719245007116690000000001030201020007000000000000005b371a06b0c9f8ef" +
	"f82e469f49f4b411a66b81d55c3469ac3b305f41527192450b00000000000000f3701ca445177867" +
	"d3c23f38bee0cdbc521f156fefee4e63df3d4416cbc26558b65da60c4c05a058246c4f8021419186" +
	"65c85e6c17fb566e87d34156d1c89675693d318984f284e36c2ea795b8a2bfd7d3952260405c5cfc" +
	"b2c2fc359e6a9108"
@(private = "file")
KAT_ROOM_LOG_CREATE_HASH :: "c74bbd99da02d8a3cdced101713f632b6b58778b95317323388701669080e33c"
@(private = "file")
KAT_PLAIN_SIGNATURE ::
	"5e9e8eb05f0eb2d3cb66253afc06c1057983c2469369a72997cb8863fa8da686d6a9b2135fcebf0c" +
	"2663d19e7fb528283ed758b947b9cd9f044dce9b480c6605"
@(private = "file")
KAT_ROOM_PLAIN_SIGNATURE ::
	"f3f4a68990f887cafab9bea8f40c2c101ced56240e5ea879c53651b8e08c5d2cccd8aafefef3b2aa" +
	"05960e04be9d8d22b29f2f23ca1e9f16699a8c7b3e9e1100"
@(private = "file")
KAT_SAFETY_NUMBER :: "63169 33002 55097 54173 25823 15407 58924 75444 38904 85841 67880 39441"

@(private = "file")
KAT_ROOM_KEY_FORWARD ::
	"010313de0e4f9a3dec1e7461450153148681526a2d1ab6239d0ac884d24e7fafa03501000b000000" +
	"00000000fb64864c8655b477eb43e9834a980f02cf339f00182b489b8e1e1e9389f6b007f8e3a2d7" +
	"5105bbbae931402668d3777ec91b9028578e01ee75e98eb4bd3edae54c377b9b96c7651610010000" +
	"cc1bc88e6494abcbd392b4e49723614a4f28fb03b0c8c29e221e64222ca719ee1d7a4623d5ee3fe2" +
	"bc4609f13f4f00d5ab833f8a7045c59276b3f3af5f2235e25bfe038b8a9ae32f7d33745373ed5422" +
	"db2c954679bffd9e96462827621b46602d606c7aa8ed80166baf0e86acd83fbb51d08290242f5ae2" +
	"d2575b6fdc669e16dcf5f9ed00adcf030ada70a6683e231b155cb1b226c56cafef80097b2c588dfc" +
	"3d3d9154b7af57ccd892504235ae0385e8907abedc460929a88e39eb1b4656ac7e568924bcfea47a" +
	"6856e2908dbae245d0f9932dadcde7cb64863d285a69f43028bb3b4b390e7fac61f80d9ae92311ce" +
	"d95807410c2a7493c999c48a0eb14b459c259e9302b2d4b21f3081e046e7fb5cf730b7dfd3eecb80" +
	"5159457bf8bdb4ace93caf847c7e035302a027ecd16a94889b47aee27c012f87959d6e2ce944e812" +
	"16c95568d2838d8dffc200fc379ed40b"

// Protocol 21: alice's voice key (epoch 3, generation 7) sealed to bob and carol.
@(private = "file")
KAT_VOICE_KEY_ENVELOPE ::
	"0104f92010622cb419e36b7830607bd640689eb1674d46ba8e3650f20a73a020c565020009000000" +
	"0000000024ca8097777ecfae9bf53dd73f2fdb867fdd0012956c7254ceadcb13ab1b04bacd861dfa" +
	"f3e2da985f8ae8bb5da76e430b00000000000000719b63a4b2d802479155b1fd683fb12f75c683cb" +
	"310edbfaf2260081f634360e48bf33fb30ad1cd48e12585c2e3db79287a3edb3d38bb6039c3169b7" +
	"15605fffb3bd6816cf4aaa4b10010000619feac73106ac8afe44d7f1dd535a6ae860b11e0a549945" +
	"09fd51bf837e04e05816a497483030ce2bc0b0d77f7a14501440fff76a205bd49893983b50dcecc7" +
	"d45948971738a610c56f92b87ceaa3798724c096599ff1daccada8fdbad252875f99d5f06f2eed38" +
	"5eb71a45f257a8832f334cc7af68c2892fb245bec3bd1707de43576ee1151fb824ab00bf3fa225fe" +
	"7f216ab6943f3ad292424a67587d39af2aee71ddaf708f0602647d7503da3908c06f21d53228de87" +
	"7c37a862e8c8db220154c5b38c5fcb009638fd33128c8edaffd9b69c289cc128181e91308e16fb52" +
	"06e5d74f2de9e92104c8adef9a48c9753c215adcc0c6239014b9785505c52ba8b3b11d3ff4b245ea" +
	"537903f42e4fc24a0abf6ef83e4dea5078c5cda4ef06784f420eab270983e445e1e1d5763ee32072" +
	"f8fa9c7268abda606f99c8ad30410c023b4cea4142d30285e229dff07f677e0c"

// Fixtures shared with dev/tools/e2ee-vectors.py.
@(private = "file")
TEST_ALICE_ID :: 7
@(private = "file")
TEST_BOB_ID :: 9
@(private = "file")
TEST_CAROL_ID :: 11
@(private = "file")
TEST_DAVE_ID :: 13
@(private = "file")
TEST_ERIN_ID :: 15
@(private = "file")
TEST_ROOM_ID :: 42
@(private = "file")
TEST_CREATED_AT :: 1_763_078_400

@(private = "file")
TestUser :: struct {
	id:         int,
	privateKey: IdentityPrivateKeyBytes,
	publicKey:  IdentityPublicKeyBytes,
}

@(private = "file")
testLabel :: proc(label: string) -> [32]u8 {
	return hashBytes(transmute([]u8)label)
}

@(private = "file")
testUser :: proc(name: string, id: int) -> TestUser {
	label := fmt.tprintf("haychat-e2ee-test-%s-identity", name)
	user := TestUser {
		id         = id,
		privateKey = IdentityPrivateKeyBytes(testLabel(label)),
	}
	publicKey, ok := identityPublicKeyFromPrivateKey(user.privateKey)
	assert(ok, "expected a test identity key")
	user.publicKey = publicKey
	return user
}

@(private)
testEncryptionKeyPair :: proc(name: string) -> EncryptionKeyPair {
	label := fmt.tprintf("haychat-e2ee-test-%s-encryption", name)
	return encryptionKeyPairFromPrivateKey(EncryptionPrivateKeyBytes(testLabel(label)))
}

@(private = "file")
testServerPublicKey :: proc() -> IdentityPublicKeyBytes {
	return testUser("server", 1).publicKey
}

// Decodes hex into the front of buffer and returns that part.
@(private = "file")
testHex :: proc(hexValue: string, buffer: []u8) -> []u8 {
	assert(len(hexValue) % 2 == 0 && len(hexValue) / 2 <= len(buffer), "test hex too long")
	bytes := buffer[:len(hexValue) / 2]
	assert(decodeHexIntoBuffer(hexValue, bytes), fmt.tprintf("expected valid hex: %s", hexValue))
	return bytes
}

@(private = "file")
testHexEqual :: proc(bytes: []u8, expectedHex: string) -> bool {
	buffer: [SEALED_ENVELOPE_V1_MAX_BYTES]u8
	expected := testHex(expectedHex, buffer[:])
	return len(bytes) == len(expected) && string(bytes) == string(expected)
}

@(private = "file")
testDirectMessageFields :: proc() -> DirectMessageAADFields {
	alice := testUser("alice", TEST_ALICE_ID)
	bob := testUser("bob", TEST_BOB_ID)
	clientMessageIDLabel := testLabel("haychat-e2ee-test-dm-client-message-id")
	fields := DirectMessageAADFields {
		serverIdentityPublicKey    = testServerPublicKey(),
		senderUserID               = alice.id,
		recipientUserID            = bob.id,
		senderIdentityPublicKey    = alice.publicKey,
		recipientIdentityPublicKey = bob.publicKey,
	}
	copy(fields.clientMessageID[:], clientMessageIDLabel[:CLIENT_MESSAGE_ID_SIZE])
	return fields
}

// Seals the direct message of the KAT_DM_ENVELOPE vector into dst.
@(private = "file")
testSealVectorDirectMessage :: proc(dst: []u8) -> []u8 {
	alice := testUser("alice", TEST_ALICE_ID)
	aliceKeys := testEncryptionKeyPair("alice")
	bobKeys := testEncryptionKeyPair("bob")
	fields := testDirectMessageFields()
	aad := makeDirectMessageAAD(fields)
	plaintext: [DIRECT_MESSAGE_PLAINTEXT_MAX_SIZE]u8
	plaintextLength, encodeOK := encodeSealedDirectMessagePlaintext("hello, bob", plaintext[:])
	assert(encodeOK, "expected the vector plaintext to encode")
	recipients := [2]EnvelopeRecipient {
		{userID = TEST_ALICE_ID, encryptionPublicKey = aliceKeys.publicKey},
		{userID = TEST_BOB_ID, encryptionPublicKey = bobKeys.publicKey},
	}
	nonceLabel := testLabel("haychat-e2ee-test-dm-nonce")
	nonce: E2EENonce
	copy(nonce[:], nonceLabel[:E2EE_NONCE_SIZE])
	n, err := sealEnvelopeWithRandomness(
		.DirectMessage,
		aad[:],
		plaintext[:plaintextLength],
		recipients[:],
		alice.privateKey,
		MessageKey(testLabel("haychat-e2ee-test-dm-message-key")),
		EncryptionPrivateKeyBytes(testLabel("haychat-e2ee-test-dm-ephemeral")),
		nonce,
		dst,
	)
	assert(err == .None, fmt.tprintf("expected the vector envelope to seal, got %v", err))
	return dst[:n]
}

// Opens data as bob with the direct message fields and returns the error only.
@(private = "file")
testOpenAsBob :: proc(data: []u8, fields: DirectMessageAADFields) -> E2EEError {
	aad := makeDirectMessageAAD(fields)
	buffer: [SEALED_ENVELOPE_V1_MAX_BYTES]u8
	_, err := openEnvelope(
		data,
		.DirectMessage,
		aad[:],
		fields.senderIdentityPublicKey,
		TEST_BOB_ID,
		testEncryptionKeyPair("bob"),
		buffer[:],
	)
	return err
}

// Replaces data's trailing envelope signature with signer's signature over aad and the rest, as
// a sender who tampers with their own envelope could. Exercises the layers under the signature.
testResign :: proc(data: []u8, domain: string, aad: []u8, signer: IdentityPrivateKeyBytes) {
	builder := strings.builder_make(context.temp_allocator)
	strings.write_string(&builder, domain)
	strings.write_bytes(&builder, aad)
	strings.write_bytes(&builder, data[:len(data) - AUTH_SIGNATURE_SIZE])
	signature, ok := signBytes(signer, builder.buf[:])
	assert(ok, "expected the test signature")
	copy(data[len(data) - AUTH_SIGNATURE_SIZE:], signature[:])
}

@(test)
testE2EEConstants :: proc(t: ^testing.T) {
	_ = t
	assert(SEALED_ENVELOPE_V1_MAX_BYTES == 8192, "expected 8192-byte envelopes")
	assert(ENCRYPTED_ROOM_MEMBERS_MAX == 100, "expected at most 100 encrypted room members")
	assert(USER_KEYS_FETCH_MAX == 64, "expected at most 64 users per key fetch")
	assert(SENDER_CHAIN_MAX_MESSAGES == 1000, "expected 1000 messages per chain")
	assert(SENDER_CHAIN_MAX_AGE_SECONDS == 604_800, "expected chains to last 7 days")
	assert(SENDER_CHAIN_MAX_AGE == 7 * 24 * time.Hour, "expected a seven-day chain age")
	assert(DIRECT_MESSAGE_AAD_SIZE == 141, fmt.tprintf("DM AAD: %d", DIRECT_MESSAGE_AAD_SIZE))
	assert(ROOM_KEY_AAD_SIZE == 91, fmt.tprintf("room key AAD: %d", ROOM_KEY_AAD_SIZE))
	assert(ROOM_MESSAGE_AAD_SIZE == 107, fmt.tprintf("room AAD: %d", ROOM_MESSAGE_AAD_SIZE))
	assert(
		ROOM_KEY_FORWARD_AAD_SIZE == 115,
		fmt.tprintf("room key forward AAD: %d", ROOM_KEY_FORWARD_AAD_SIZE),
	)
	assert(VOICE_KEY_AAD_SIZE == 104, fmt.tprintf("voice key AAD: %d", VOICE_KEY_AAD_SIZE))
	assert(VOICE_KEY_PLAINTEXT_SIZE == 77, "expected a 77-byte voice key plaintext")
	assert(
		sealedEnvelopeSize(ENCRYPTED_ROOM_MEMBERS_MAX, VOICE_KEY_PLAINTEXT_SIZE) <=
		SEALED_ENVELOPE_V1_MAX_BYTES,
		"expected a voice key to 100 members to fit",
	)
	assert(int(EnvelopeKind.VoiceKey) == 4, "expected the VoiceKey envelope kind to stay 4")
	assert(int(EnvelopeKind.OwnDevice) == 5, "expected the OwnDevice envelope kind to stay 5")
	assert(
		ENCRYPTION_KEY_BUNDLE_SIGNED_SIZE == 102,
		fmt.tprintf("bundle: %d", ENCRYPTION_KEY_BUNDLE_SIGNED_SIZE),
	)
	assert(
		ENCRYPTION_KEY_BUNDLE_V2_SIGNED_SIZE == 1287,
		fmt.tprintf("expected a 1287-byte bundle v2, got %d", ENCRYPTION_KEY_BUNDLE_V2_SIGNED_SIZE),
	)
	assert(KEM_PUBLIC_KEY_SIZE == 1184, "expected 1184-byte ML-KEM-768 keys")
	assert(KEM_SEED_SIZE == 64, "expected 64-byte ML-KEM seeds")
	assert(int(KEMAlgorithm.MLKEM768) == 1, "expected ML-KEM-768 to stay algorithm 1")
	assert(SENDER_KEY_DISTRIBUTION_SIZE == 69, "expected a 69-byte key distribution")
	assert(KEY_WRAP_SIZE == 56, "expected 56-byte wraps")
	assert(SEALED_ENVELOPE_OVERHEAD == 144, "expected 144 bytes of envelope overhead")
	assert(SEALED_ROOM_MESSAGE_OVERHEAD == 169, "expected 169 bytes of room message overhead")
	assert(ROOM_LOG_ENTRY_MIN_BYTES == 203, "expected 203-byte minimal log entries")
	assert(ROOM_LOG_ENTRY_MAX_BYTES == 4208, "expected 4208-byte maximal log entries")
	assert(
		sealedEnvelopeSize(ENCRYPTED_ROOM_MEMBERS_MAX, 68) <= SEALED_ENVELOPE_V1_MAX_BYTES,
		"expected a key distribution to 100 members to fit",
	)
	assert(
		sealedEnvelopeSize(2, DIRECT_MESSAGE_PLAINTEXT_MAX_SIZE) <= SEALED_ENVELOPE_V1_MAX_BYTES,
		"expected the longest direct message to fit",
	)
	assert(
		sealedRoomMessageSize(DIRECT_MESSAGE_PLAINTEXT_MAX_SIZE) <= SEALED_ROOM_MESSAGE_MAX_BYTES,
		"expected the longest room message to fit",
	)

	// No signed domain may be a prefix of another, or one signature could be read as two kinds.
	domains := [?]string {
		ENCRYPTION_KEY_BUNDLE_DOMAIN,
		ENCRYPTION_KEY_BUNDLE_V2_DOMAIN,
		ENVELOPE_SIGNATURE_DOMAIN,
		PLAINTEXT_DIRECT_MESSAGE_DOMAIN,
		ROOM_MESSAGE_SIGNATURE_DOMAIN,
		ROOM_LOG_SIGNATURE_DOMAIN,
		PLAINTEXT_ROOM_MESSAGE_DOMAIN,
		PLAINTEXT_DIRECT_MESSAGE_V2_DOMAIN,
		PLAINTEXT_ROOM_MESSAGE_V2_DOMAIN,
		PLAINTEXT_DIRECT_MESSAGE_V3_DOMAIN,
		PLAINTEXT_ROOM_MESSAGE_V3_DOMAIN,
		// Protocol 30 (#76): edits and deletes.
		ROOM_MESSAGE_EDIT_DOMAIN,
		DIRECT_MESSAGE_EDIT_DOMAIN,
		ROOM_MESSAGE_DELETE_DOMAIN,
		DIRECT_MESSAGE_DELETE_DOMAIN,
	}
	for domain, index in domains {
		for other, otherIndex in domains {
			if index != otherIndex {
				assert(
					!strings.has_prefix(domain, other),
					fmt.tprintf("expected %q not to start with %q", domain, other),
				)
			}
		}
	}
	// The same for the AAD labels, so no AAD can be read as one of another kind.
	labels := [?]string {
		DIRECT_MESSAGE_AAD_DOMAIN,
		ROOM_KEY_AAD_DOMAIN,
		ROOM_KEY_FORWARD_AAD_DOMAIN,
		ROOM_MESSAGE_AAD_DOMAIN,
		VOICE_KEY_AAD_DOMAIN,
		VOICE_FRAME_AAD_DOMAIN,
		// Protocol 36: the video key info and frame AAD.
		VIDEO_KEY_INFO,
		VIDEO_FRAME_AAD_DOMAIN,
		// And the signature domains and HKDF labels, so a voice label is never read as one.
		ENCRYPTION_KEY_BUNDLE_DOMAIN,
		ENCRYPTION_KEY_BUNDLE_V2_DOMAIN,
		ENVELOPE_SIGNATURE_DOMAIN,
		ENVELOPE_WRAP_INFO,
		PLAINTEXT_DIRECT_MESSAGE_DOMAIN,
		ROOM_MESSAGE_SIGNATURE_DOMAIN,
		ROOM_LOG_SIGNATURE_DOMAIN,
		SENDER_CHAIN_MESSAGE_INFO,
		SENDER_CHAIN_STEP_INFO,
		SAFETY_NUMBER_DOMAIN,
		PLAINTEXT_ROOM_MESSAGE_DOMAIN,
		ROOM_MESSAGE_EDIT_DOMAIN,
		DIRECT_MESSAGE_EDIT_DOMAIN,
		ROOM_MESSAGE_DELETE_DOMAIN,
		DIRECT_MESSAGE_DELETE_DOMAIN,
	}
	for label, index in labels {
		for other, otherIndex in labels {
			if index != otherIndex {
				assert(
					!strings.has_prefix(label, other),
					fmt.tprintf("expected %q not to start with %q", label, other),
				)
			}
		}
	}
}

@(test)
testE2EEFixturesMatchVectors :: proc(t: ^testing.T) {
	_ = t
	server := testServerPublicKey()
	alice := testUser("alice", TEST_ALICE_ID)
	aliceKeys := testEncryptionKeyPair("alice")
	assert(testHexEqual(server[:], KAT_SERVER_PUBLIC), "expected the vector server key")
	assert(testHexEqual(alice.publicKey[:], KAT_ALICE_PUBLIC), "expected the vector alice key")
	assert(
		testHexEqual(aliceKeys.publicKey[:], KAT_ALICE_ENCRYPTION_PUBLIC),
		"expected the vector alice encryption key",
	)
}

// The vector's ML-KEM key (dev/tools/e2ee-vectors.py, test_kem_public_key): a pattern whose
// 12-bit coefficients are all below 3329, then rho.
@(private = "file")
testVectorKEMPublicKey :: proc() -> KEMPublicKeyBytes {
	key: KEMPublicKeyBytes
	for index in 0 ..< 1152 {
		key[index] = u8(index % 13)
	}
	rho := testLabel("haychat-e2ee-test-kem-rho")
	copy(key[1152:], rho[:])
	return key
}

// A deterministic ML-KEM seed per name.
@(private = "file")
testKEMSeed :: proc(name: string) -> KEMSeedBytes {
	seed: KEMSeedBytes
	first := testLabel(fmt.tprintf("haychat-e2ee-test-%s-kem-d", name))
	second := testLabel(fmt.tprintf("haychat-e2ee-test-%s-kem-z", name))
	copy(seed[:32], first[:])
	copy(seed[32:], second[:])
	return seed
}

// A test user's ML-KEM-768 key from testKEMSeed, parsed both ways (to open and to seal to).
@(private)
TestKEMKey :: struct {
	decapsulation: mlkem.Decapsulation_Key,
	encapsulation: mlkem.Encapsulation_Key,
	publicKey:     KEMPublicKeyBytes,
}

@(private)
testKEMKey :: proc(name: string) -> ^TestKEMKey {
	key := new(TestKEMKey, context.temp_allocator)
	publicKey, ok := kemKeyPairFromSeed(testKEMSeed(name), &key.decapsulation)
	assert(ok, "expected a test ML-KEM key")
	key.publicKey = publicKey
	mlkem.encapsulation_key_set_decaps(&key.encapsulation, &key.decapsulation)
	return key
}

// A recipient with the test user's X25519 and ML-KEM keys.
@(private)
testRecipient :: proc(name: string, id: int) -> EnvelopeRecipient {
	return EnvelopeRecipient {
		userID = id,
		encryptionPublicKey = testEncryptionKeyPair(name).publicKey,
		kemPublicKey = &testKEMKey(name).encapsulation,
	}
}

@(test)
testEncryptionKeyBundle :: proc(t: ^testing.T) {
	_ = t
	alice := testUser("alice", TEST_ALICE_ID)
	bob := testUser("bob", TEST_BOB_ID)
	aliceKeys := testEncryptionKeyPair("alice")
	kemKey := testVectorKEMPublicKey()

	bundle, err := signEncryptionKeyBundle(
		alice.privateKey,
		aliceKeys.publicKey,
		kemKey,
		TEST_CREATED_AT,
	)
	assert(err == .None, fmt.tprintf("expected the bundle to sign, got %v", err))
	assert(bundle.identityPublicKey == alice.publicKey, "expected the bundle's identity key")
	assert(bundle.kemAlgorithm == .MLKEM768, "expected the ML-KEM-768 algorithm byte")
	assert(
		testHexEqual(bundle.signature[:], KAT_BUNDLE_V2_SIGNATURE),
		fmt.tprintf("expected the v2 vector, got %x", bundle.signature),
	)
	assert(checkEncryptionKeyBundle(bundle) == .None, "expected the bundle to verify")
	assert(verifyEncryptionKeyBundle(bundle), "expected the bundle to verify")
	signed: EncryptionKeyBundleV2SignedBytes
	makeEncryptionKeyBundleV2SignedBytes(&bundle, &signed)
	assert(
		string(signed[:30]) == ENCRYPTION_KEY_BUNDLE_V2_DOMAIN &&
		signed[94] == 1 &&
		signed[95] == kemKey[0] &&
		signed[1278] == kemKey[KEM_PUBLIC_KEY_SIZE - 1] &&
		endian.unchecked_get_u64le(signed[1279:]) == TEST_CREATED_AT,
		"expected domain || identity || X25519 || algorithm || ML-KEM key || createdAt",
	)

	Case :: struct {
		name:     string,
		change:   proc(bundle: ^EncryptionKeyBundle),
		expected: EncryptionKeyBundleError,
	}
	cases := [?]Case {
		{"createdAt", proc(b: ^EncryptionKeyBundle) {b.createdAt += 1}, .BadSignature},
		{
			"encryption key",
			proc(b: ^EncryptionKeyBundle) {
				b.encryptionPublicKey = testEncryptionKeyPair("bob").publicKey
			},
			.BadSignature,
		},
		{
			"identity key",
			proc(b: ^EncryptionKeyBundle) {
				b.identityPublicKey = testUser("bob", TEST_BOB_ID).publicKey
			},
			.BadSignature,
		},
		{"signature bit", proc(b: ^EncryptionKeyBundle) {b.signature[10] ~= 0x01}, .BadSignature},
		// rho is not range-checked: a changed byte there only breaks the signature.
		{
			"ML-KEM key rho",
			proc(b: ^EncryptionKeyBundle) {b.kemPublicKey[1180] ~= 0x01},
			.BadSignature,
		},
		{
			"no algorithm",
			proc(b: ^EncryptionKeyBundle) {b.kemAlgorithm = .None},
			.UnsupportedKEMAlgorithm,
		},
		{
			"unknown algorithm",
			proc(b: ^EncryptionKeyBundle) {b.kemAlgorithm = KEMAlgorithm(2)},
			.UnsupportedKEMAlgorithm,
		},
		// A coefficient of 0xFFF is above the modulus 3329: the key fails FIPS 203's check.
		{
			"ML-KEM key modulus",
			proc(b: ^EncryptionKeyBundle) {b.kemPublicKey[0] = 0xff; b.kemPublicKey[1] |= 0x0f},
			.BadKEMPublicKey,
		},
	}
	for c in cases {
		changed := bundle
		c.change(&changed)
		got := checkEncryptionKeyBundle(changed)
		assert(got == c.expected, fmt.tprintf("%s: expected %v, got %v", c.name, c.expected, got))
	}
	_ = bob

	// A bad ML-KEM key is not signed either.
	badKEM := kemKey
	badKEM[0] = 0xff
	badKEM[1] = 0xff
	_, badErr := signEncryptionKeyBundle(alice.privateKey, aliceKeys.publicKey, badKEM, 1)
	assert(badErr == .BadKEMPublicKey, fmt.tprintf("expected BadKEMPublicKey, got %v", badErr))

	// Version 1 still signs and verifies its own bytes (benchmarks), and never passes as v2.
	v1, v1OK := signEncryptionKeyBundleV1(alice.privateKey, aliceKeys.publicKey, TEST_CREATED_AT)
	assert(v1OK, "expected the v1 bundle to sign")
	assert(testHexEqual(v1.signature[:], KAT_BUNDLE_SIGNATURE), "expected the v1 vector")
	assert(verifyEncryptionKeyBundleV1(v1), "expected the v1 bundle to verify")
	assert(
		checkEncryptionKeyBundle(v1) == .UnsupportedKEMAlgorithm,
		"expected a v1 bundle to be refused as v2",
	)

	// Small-order X25519 keys: zero, one, and the order-8 point from RFC 7748's examples.
	zero: EncryptionPublicKeyBytes
	one: EncryptionPublicKeyBytes
	one[0] = 1
	orderEight: EncryptionPublicKeyBytes
	testHex(
		"e0eb7a7c3b41b8ae1656e3faf19fc46ada098deb9c32b1fd866205165f49b800",
		orderEight[:],
	)
	for weak in ([?]EncryptionPublicKeyBytes{zero, one, orderEight}) {
		assert(!encryptionPublicKeyIsValid(weak), "expected a small-order key to be refused")
		_, signErr := signEncryptionKeyBundle(alice.privateKey, weak, kemKey, TEST_CREATED_AT)
		assert(signErr == .BadEncryptionKey, "expected a small-order key not to be signed")
		_, v1SignOK := signEncryptionKeyBundleV1(alice.privateKey, weak, TEST_CREATED_AT)
		assert(!v1SignOK, "expected a small-order key not to be signed as v1")
		weakBundle := bundle
		weakBundle.encryptionPublicKey = weak
		assert(
			checkEncryptionKeyBundle(weakBundle) == .BadEncryptionKey,
			"expected a small-order key to be refused in a bundle",
		)
	}
	assert(encryptionPublicKeyIsValid(aliceKeys.publicKey), "expected a real key to be valid")

	generated, generatedOK := generateEncryptionKeyPair()
	assert(generatedOK, "expected a generated encryption key")
	derived := encryptionKeyPairFromPrivateKey(generated.privateKey)
	assert(derived.publicKey == generated.publicKey, "expected the public key to rederive")
	EncryptionKeyPair_wipe(&generated)
	assert(generated == EncryptionKeyPair{}, "expected the wiped key pair to be zero")
}

// Protocol 43 (#259): the bundle digest is the independent vector's, a pin's fields (which hold
// only the ML-KEM key's hash) and the bundle itself give the same one, and every signed field
// changes it.
@(test)
testEncryptionKeyBundleDigest :: proc(t: ^testing.T) {
	_ = t
	alice := testUser("alice", TEST_ALICE_ID)
	aliceKeys := testEncryptionKeyPair("alice")
	bundle, err := signEncryptionKeyBundle(
		alice.privateKey,
		aliceKeys.publicKey,
		testVectorKEMPublicKey(),
		TEST_CREATED_AT,
	)
	assert(err == .None, fmt.tprintf("expected the bundle to sign, got %v", err))
	fromPin := encryptionKeyBundleDigest(
		alice.publicKey,
		aliceKeys.publicKey,
		.MLKEM768,
		kemPublicKeyDigest(bundle.kemPublicKey),
		TEST_CREATED_AT,
	)
	assert(
		testHexEqual(fromPin[:], KAT_BUNDLE_DIGEST),
		fmt.tprintf("expected the digest vector, got %x", fromPin),
	)
	named := UserKeyBundle_digest(UserKeyBundle_fromEncryptionKeyBundle(bundle, 7))
	// Protocol 50 (#86): of an account with one device, its account key, and no list.
	ofAccount := accountKeyDigest(
		alice.publicKey,
		nil,
		{{deviceKey = DevicePublicKeyBytes(alice.publicKey), digest = fromPin}},
	)
	assert(
		named == UserKeyDigest{userId = 7, digest = ofAccount} && ofAccount != fromPin,
		fmt.tprintf("expected the digest of an account with this bundle, got %v", named),
	)

	changes := [?]proc(b: ^EncryptionKeyBundle) {
		proc(b: ^EncryptionKeyBundle) {b.identityPublicKey[3] ~= 1},
		proc(b: ^EncryptionKeyBundle) {b.encryptionPublicKey[31] ~= 1},
		proc(b: ^EncryptionKeyBundle) {b.kemAlgorithm = .None},
		proc(b: ^EncryptionKeyBundle) {b.kemPublicKey[1183] ~= 1},
		proc(b: ^EncryptionKeyBundle) {b.createdAt += 1},
	}
	for change, index in changes {
		changed := bundle
		change(&changed)
		other := UserKeyBundle_digest(UserKeyBundle_fromEncryptionKeyBundle(changed, 7))
		assert(other.digest != named.digest, fmt.tprintf("expected change %d to change it", index))
	}
}

// The ML-KEM key from its seed: deterministic, the public half the decapsulation key's, a
// signed bundle from the seed verifies, and the digest is SHA-256 of the key.
@(test)
testKEMKeyFromSeed :: proc(t: ^testing.T) {
	_ = t
	seed := testKEMSeed("alice")
	first: mlkem.Decapsulation_Key
	defer mlkem.decapsulation_key_clear(&first)
	second: mlkem.Decapsulation_Key
	defer mlkem.decapsulation_key_clear(&second)
	publicA, okA := kemKeyPairFromSeed(seed, &first)
	publicB, okB := kemKeyPairFromSeed(seed, &second)
	assert(okA && okB && publicA == publicB, "expected one seed to give one ML-KEM key")
	other, otherOK := kemKeyPairFromSeed(testKEMSeed("bob"), &second)
	assert(otherOK && other != publicA, "expected another seed to give another key")
	seedBack: [KEM_SEED_SIZE]u8
	mlkem.decapsulation_key_bytes(&first, seedBack[:])
	assert(KEMSeedBytes(seedBack) == seed, "expected the decapsulation key to keep its seed")
	assert(kemPublicKeyIsValid(.MLKEM768, publicA), "expected the derived key to be valid")
	assert(!kemPublicKeyIsValid(.None, publicA), "expected no algorithm to be refused")

	parsed: mlkem.Encapsulation_Key
	assert(kemPublicKeyParse(.MLKEM768, publicA, &parsed), "expected the key to parse")
	reencoded: KEMPublicKeyBytes
	mlkem.encapsulation_key_bytes(&parsed, reencoded[:])
	assert(reencoded == publicA, "expected the parsed key to encode back")

	// Encapsulating to the parsed key decapsulates with the seed's key.
	secret: [mlkem.SHARED_SECRET_SIZE]u8
	ciphertext: [1088]u8
	assert(mlkem.encaps(&parsed, secret[:], ciphertext[:]), "expected an encapsulation")
	opened: [mlkem.SHARED_SECRET_SIZE]u8
	assert(mlkem.decaps(&first, ciphertext[:], opened[:]), "expected a decapsulation")
	assert(opened == secret, "expected both sides to share the secret")

	digest := kemPublicKeyDigest(publicA)
	expected: [32]u8
	crypto_hash.hash_bytes_to_buffer(.SHA256, publicA[:], expected[:])
	assert(digest == expected, "expected the digest to be SHA-256 of the key")

	alice := testUser("alice", TEST_ALICE_ID)
	aliceKeys := testEncryptionKeyPair("alice")
	bundle, err := signEncryptionKeyBundleFromSeed(
		alice.privateKey,
		aliceKeys.publicKey,
		seed,
		TEST_CREATED_AT,
	)
	assert(err == .None && bundle.kemPublicKey == publicA, "expected the seed's key signed")
	assert(verifyEncryptionKeyBundle(bundle), "expected the bundle from a seed to verify")
}

@(test)
testDirectMessageEnvelopeVector :: proc(t: ^testing.T) {
	_ = t
	buffer: [SEALED_ENVELOPE_V1_MAX_BYTES]u8
	sealed := testSealVectorDirectMessage(buffer[:])
	assert(
		testHexEqual(sealed, KAT_DM_ENVELOPE),
		fmt.tprintf("expected the vector envelope, got %x", sealed),
	)

	// The wrap key the independent implementation derived for bob.
	fields := testDirectMessageFields()
	aad := makeDirectMessageAAD(fields)
	bobKeys := testEncryptionKeyPair("bob")
	ephemeral := encryptionKeyPairFromPrivateKey(
		EncryptionPrivateKeyBytes(testLabel("haychat-e2ee-test-dm-ephemeral")),
	)
	sharedSecret: [32]u8
	ephemeralPrivate := ephemeral.privateKey
	bobPublic := bobKeys.publicKey
	x25519.scalarmult(sharedSecret[:], ephemeralPrivate[:], bobPublic[:])
	wrapKey := deriveEnvelopeWrapKey(
		sharedSecret,
		ephemeral.publicKey,
		bobKeys.publicKey,
		.DirectMessage,
		aad[:],
	)
	assert(testHexEqual(wrapKey[:], KAT_DM_WRAP_KEY_BOB), "expected the vector wrap key")

	// The Python envelope opens for both wraps, through every entry point.
	vectorBuffer: [SEALED_ENVELOPE_V1_MAX_BYTES]u8
	vector := testHex(KAT_DM_ENVELOPE, vectorBuffer[:])
	assert(verifyDirectMessageEnvelope(vector, fields) == .None, "expected the server check")
	for reader in ([?]struct {
			id:   int,
			name: string,
		}{{TEST_BOB_ID, "bob"}, {TEST_ALICE_ID, "alice"}}) {
		keys := testEncryptionKeyPair(reader.name)
		opened, err := openDirectMessage(vector, fields, reader.id, keys)
		defer SealedDirectMessagePlaintext_deinit(&opened)
		assert(err == .None, fmt.tprintf("expected %s to open, got %v", reader.name, err))
		assert(opened.content == "hello, bob", fmt.tprintf("got %q", opened.content))
	}

	envelope, decodeErr := decodeSealedEnvelope(vector)
	assert(decodeErr == .None, "expected the vector to decode")
	assert(envelope.kind == .DirectMessage && envelope.wrapCount == 2, "expected two wraps")
	assert(SealedEnvelope_wrap(envelope, 0).recipientUserID == TEST_ALICE_ID, "sender first")
	assert(SealedEnvelope_wrap(envelope, 1).recipientUserID == TEST_BOB_ID, "recipient second")
	_, found := SealedEnvelope_findWrap(envelope, TEST_CAROL_ID)
	assert(!found, "expected no wrap for carol")
}

@(test)
testEnvelopeRoundTripOneAndManyRecipients :: proc(t: ^testing.T) {
	_ = t
	alice := testUser("alice", TEST_ALICE_ID)
	aad := [?]u8{1, 2, 3}
	plaintext := "a sender key, or anything else"
	buffer: [SEALED_ENVELOPE_V1_MAX_BYTES]u8
	opened: [SEALED_ENVELOPE_V1_MAX_BYTES]u8

	// One recipient: the sender alone.
	aliceKeys := testEncryptionKeyPair("alice")
	single := [1]EnvelopeRecipient{{TEST_ALICE_ID, aliceKeys.publicKey, nil}}
	n, err := sealEnvelope(
		.RoomKeyForward,
		aad[:],
		transmute([]u8)plaintext,
		single[:],
		alice.privateKey,
		buffer[:],
	)
	assert(err == .None, fmt.tprintf("expected one recipient to seal, got %v", err))
	assert(n == sealedEnvelopeSize(1, len(plaintext)), "expected the computed size")
	result, openErr := openEnvelope(
		buffer[:n],
		.RoomKeyForward,
		aad[:],
		alice.publicKey,
		TEST_ALICE_ID,
		aliceKeys,
		opened[:],
	)
	assert(openErr == .None && string(result) == plaintext, "expected the sender's wrap to open")

	// ENCRYPTED_ROOM_MEMBERS_MAX recipients, each opening its own wrap.
	recipients: [ENCRYPTED_ROOM_MEMBERS_MAX + 1]EnvelopeRecipient
	keyPairs: [ENCRYPTED_ROOM_MEMBERS_MAX + 1]EncryptionKeyPair
	for index in 0 ..< len(recipients) {
		keyPairs[index] = testEncryptionKeyPair(fmt.tprintf("member-%d", index))
		recipients[index] = {100 + index, keyPairs[index].publicKey, nil}
	}
	n, err = sealEnvelope(
		.SenderKey,
		aad[:],
		transmute([]u8)plaintext,
		recipients[:ENCRYPTED_ROOM_MEMBERS_MAX],
		alice.privateKey,
		buffer[:],
	)
	assert(err == .None, fmt.tprintf("expected 100 recipients to seal, got %v", err))
	for index in 0 ..< ENCRYPTED_ROOM_MEMBERS_MAX {
		result, openErr = openEnvelope(
			buffer[:n],
			.SenderKey,
			aad[:],
			alice.publicKey,
			recipients[index].userID,
			keyPairs[index],
			opened[:],
		)
		assert(openErr == .None, fmt.tprintf("recipient %d: %v", index, openErr))
		assert(string(result) == plaintext, "expected every recipient's plaintext")
	}
	_, openErr = openEnvelope(
		buffer[:n],
		.SenderKey,
		aad[:],
		alice.publicKey,
		recipients[ENCRYPTED_ROOM_MEMBERS_MAX].userID,
		keyPairs[ENCRYPTED_ROOM_MEMBERS_MAX],
		opened[:],
	)
	assert(openErr == .NoWrapForRecipient, fmt.tprintf("non-recipient: %v", openErr))
	// The right wrap with the wrong private key.
	_, openErr = openEnvelope(
		buffer[:n],
		.SenderKey,
		aad[:],
		alice.publicKey,
		recipients[0].userID,
		keyPairs[1],
		opened[:],
	)
	assert(openErr == .BadWrap, fmt.tprintf("wrong private key: %v", openErr))
	_, openErr = openEnvelope(
		buffer[:n],
		.SenderKey,
		aad[:],
		alice.publicKey,
		recipients[0].userID,
		keyPairs[0],
		opened[:len(plaintext)],
	)
	assert(openErr == .BufferTooSmall, fmt.tprintf("small dst: %v", openErr))

	// Refused inputs, each with its own error.
	sealCase :: proc(
		recipients: []EnvelopeRecipient,
		plaintext: []u8,
		aad: []u8,
		dst: []u8,
	) -> E2EEError {
		alice := testUser("alice", TEST_ALICE_ID)
		_, err := sealEnvelope(.SenderKey, aad, plaintext, recipients, alice.privateKey, dst)
		return err
	}
	text := transmute([]u8)plaintext
	tooMany := make([]EnvelopeRecipient, SEALED_ENVELOPE_MAX_WRAPS + 1, context.temp_allocator)
	assert(sealCase(tooMany, text, aad[:], buffer[:]) == .BadWrapCount, "501 recipients")
	assert(sealCase(nil, text, aad[:], buffer[:]) == .NoRecipients, "no recipients")
	duplicate := [2]EnvelopeRecipient{recipients[0], recipients[0]}
	assert(
		sealCase(duplicate[:], text, aad[:], buffer[:]) == .DuplicateRecipient,
		"duplicate recipient",
	)
	badID := [1]EnvelopeRecipient{{0, aliceKeys.publicKey, nil}}
	assert(sealCase(badID[:], text, aad[:], buffer[:]) == .BadRecipientUserID, "user ID 0")
	weak := [2]EnvelopeRecipient{recipients[0], {200, EncryptionPublicKeyBytes{}, nil}}
	clean: [SEALED_ENVELOPE_V1_MAX_BYTES]u8
	assert(sealCase(weak[:], text, aad[:], clean[:]) == .BadRecipientKey, "small-order key")
	assert(clean == [SEALED_ENVELOPE_V1_MAX_BYTES]u8{}, "expected no partial envelope on failure")
	huge: [SEALED_ENVELOPE_V1_MAX_BYTES]u8
	assert(sealCase(single[:], huge[:], aad[:], buffer[:]) == .PlaintextTooLarge, "too large")
	assert(sealCase(single[:], text, aad[:], buffer[:100]) == .BufferTooSmall, "small dst")
	longAAD: [E2EE_AAD_MAX_BYTES + 1]u8
	assert(sealCase(single[:], text, longAAD[:], buffer[:]) == .AADTooLarge, "long AAD")
}

@(test)
testEnvelopeEveryTamperFails :: proc(t: ^testing.T) {
	_ = t
	fields := testDirectMessageFields()
	vectorBuffer: [SEALED_ENVELOPE_V1_MAX_BYTES]u8
	vector := testHex(KAT_DM_ENVELOPE, vectorBuffer[:])
	assert(testOpenAsBob(vector, fields) == .None, "expected the untouched vector to open")

	// A flipped bit anywhere: the signature covers every byte before it, so nothing opens.
	for index in 0 ..< len(vector) {
		for bit in ([?]u8{0x01, 0x80}) {
			vector[index] ~= bit
			err := testOpenAsBob(vector, fields)
			vector[index] ~= bit
			assert(err != .None, fmt.tprintf("byte %d bit %x opened", index, bit))
		}
	}

	// Below the signature: a sender who re-signs a tampered envelope still fails each layer.
	alice := testUser("alice", TEST_ALICE_ID)
	aad := makeDirectMessageAAD(fields)
	envelope, _ := decodeSealedEnvelope(vector)
	bobWrapStart := SEALED_ENVELOPE_HEADER_SIZE + KEY_WRAP_SIZE + 8
	ciphertextStart := SEALED_ENVELOPE_HEADER_SIZE + 2 * KEY_WRAP_SIZE + E2EE_NONCE_SIZE + 4
	cases := [?]struct {
		offset:   int,
		expected: E2EEError,
	} {
		{2, .BadWrap}, // the ephemeral key changes every wrap key
		{bobWrapStart, .BadWrap}, // bob's wrapped key
		{bobWrapStart + 40, .BadWrap}, // bob's wrap tag
		{ciphertextStart - 4 - 1, .BadCiphertext}, // the nonce
		{ciphertextStart, .BadCiphertext}, // the body
		{ciphertextStart + len(envelope.ciphertext) - 1, .BadCiphertext}, // the body's tag
	}
	for tamper in cases {
		copied: [SEALED_ENVELOPE_V1_MAX_BYTES]u8
		data := copied[:len(vector)]
		copy(data, vector)
		data[tamper.offset] ~= 0x04
		testResign(data, ENVELOPE_SIGNATURE_DOMAIN, aad[:], alice.privateKey)
		err := testOpenAsBob(data, fields)
		assert(
			err == tamper.expected,
			fmt.tprintf("offset %d: expected %v, got %v", tamper.offset, tamper.expected, err),
		)
	}

	// A small-order ephemeral key, re-signed: refused before any wrap is tried.
	zeroEphemeral: [SEALED_ENVELOPE_V1_MAX_BYTES]u8
	zeroData := zeroEphemeral[:len(vector)]
	copy(zeroData, vector)
	for index in 2 ..< 2 + ENCRYPTION_PUBLIC_KEY_SIZE {
		zeroData[index] = 0
	}
	testResign(zeroData, ENVELOPE_SIGNATURE_DOMAIN, aad[:], alice.privateKey)
	zeroErr := testOpenAsBob(zeroData, fields)
	assert(zeroErr == .BadEphemeralKey, fmt.tprintf("expected BadEphemeralKey, got %v", zeroErr))

	// The kind byte, re-signed: a valid envelope of another kind.
	copied: [SEALED_ENVELOPE_V1_MAX_BYTES]u8
	data := copied[:len(vector)]
	copy(data, vector)
	data[1] = u8(EnvelopeKind.SenderKey)
	testResign(data, ENVELOPE_SIGNATURE_DOMAIN, aad[:], alice.privateKey)
	assert(testOpenAsBob(data, fields) == .WrongKind, "expected WrongKind")
	assert(verifyDirectMessageEnvelope(data, fields) == .WrongKind, "expected the server's too")
}

@(test)
testEnvelopeWrapMovedToAnotherRecipient :: proc(t: ^testing.T) {
	_ = t
	fields := testDirectMessageFields()
	aad := makeDirectMessageAAD(fields)
	alice := testUser("alice", TEST_ALICE_ID)
	vectorBuffer: [SEALED_ENVELOPE_V1_MAX_BYTES]u8
	vector := testHex(KAT_DM_ENVELOPE, vectorBuffer[:])

	// Swap the two wraps' user IDs: alice's wrap now claims to be bob's.
	aliceIDOffset := SEALED_ENVELOPE_HEADER_SIZE
	bobIDOffset := SEALED_ENVELOPE_HEADER_SIZE + KEY_WRAP_SIZE
	endian.unchecked_put_u64le(vector[aliceIDOffset:], u64(TEST_BOB_ID))
	endian.unchecked_put_u64le(vector[bobIDOffset:], u64(TEST_ALICE_ID))
	assert(testOpenAsBob(vector, fields) == .BadSignature, "expected the server's swap to fail")

	// Even the sender cannot make a wrap open for someone it was not sealed to.
	testResign(vector, ENVELOPE_SIGNATURE_DOMAIN, aad[:], alice.privateKey)
	assert(testOpenAsBob(vector, fields) == .BadWrap, "expected the moved wrap not to open")
}

@(test)
testEnvelopeAADFieldsAreBound :: proc(t: ^testing.T) {
	_ = t
	fields := testDirectMessageFields()
	carol := testUser("carol", TEST_CAROL_ID)
	vectorBuffer: [SEALED_ENVELOPE_V1_MAX_BYTES]u8
	vector := testHex(KAT_DM_ENVELOPE, vectorBuffer[:])

	changes: [6]DirectMessageAADFields
	for &change in changes {
		change = fields
	}
	changes[0].serverIdentityPublicKey = carol.publicKey
	changes[1].senderUserID = TEST_CAROL_ID
	changes[2].recipientUserID = TEST_CAROL_ID
	changes[3].senderIdentityPublicKey[0] ~= 0x01
	changes[4].recipientIdentityPublicKey = carol.publicKey
	changes[5].clientMessageID[15] ~= 0x01
	for change, index in changes {
		// The opener checks the signature against changes[index].senderIdentityPublicKey; for
		// change 3 that is not alice's key, which fails as BadSignature or BadSenderKey.
		err := testOpenAsBob(vector, change)
		assert(
			err == .BadSignature || err == .BadSenderKey,
			fmt.tprintf("AAD change %d: %v", index, err),
		)
		assert(verifyDirectMessageEnvelope(vector, change) != .None, "server check must fail")
	}

	// The AAD is also bound below the signature: re-signed for another AAD, the wraps fail.
	alice := testUser("alice", TEST_ALICE_ID)
	moved := fields
	moved.clientMessageID[0] ~= 0x01
	movedAAD := makeDirectMessageAAD(moved)
	testResign(vector, ENVELOPE_SIGNATURE_DOMAIN, movedAAD[:], alice.privateKey)
	assert(testOpenAsBob(vector, moved) == .BadWrap, "expected the AAD in the wrap key")
}

@(test)
testEnvelopeWrongSigner :: proc(t: ^testing.T) {
	_ = t
	fields := testDirectMessageFields()
	bob := testUser("bob", TEST_BOB_ID)
	vectorBuffer: [SEALED_ENVELOPE_V1_MAX_BYTES]u8
	vector := testHex(KAT_DM_ENVELOPE, vectorBuffer[:])
	aad := makeDirectMessageAAD(fields)
	opened: [SEALED_ENVELOPE_V1_MAX_BYTES]u8

	_, err := openEnvelope(
		vector,
		.DirectMessage,
		aad[:],
		bob.publicKey,
		TEST_BOB_ID,
		testEncryptionKeyPair("bob"),
		opened[:],
	)
	assert(err == .BadSignature, fmt.tprintf("expected bob's pin to refuse, got %v", err))

	invalidKey: IdentityPublicKeyBytes
	for &value in invalidKey {
		value = 0xFF
	}
	_, err = openEnvelope(
		vector,
		.DirectMessage,
		aad[:],
		invalidKey,
		TEST_BOB_ID,
		testEncryptionKeyPair("bob"),
		opened[:],
	)
	assert(err == .BadSenderKey, fmt.tprintf("expected an invalid pin, got %v", err))

	// Signed by bob while the AAD names alice as the sender: the sealer refuses.
	buffer: [SEALED_ENVELOPE_V1_MAX_BYTES]u8
	_, err = sealDirectMessage(
		fields,
		"hi",
		{
			{
				fields.senderUserID,
				testEncryptionKeyPair("alice").publicKey,
				&testKEMKey("alice").encapsulation,
			},
			{
				fields.recipientUserID,
				testEncryptionKeyPair("bob").publicKey,
				&testKEMKey("bob").encapsulation,
			},
		},
		bob.privateKey,
		buffer[:],
	)
	assert(err == .BadSigningKey, fmt.tprintf("expected BadSigningKey, got %v", err))
}

@(test)
testEnvelopeTruncationAndStructure :: proc(t: ^testing.T) {
	_ = t
	fields := testDirectMessageFields()
	vectorBuffer: [SEALED_ENVELOPE_V1_MAX_BYTES + 1]u8
	vector := testHex(KAT_DM_ENVELOPE, vectorBuffer[:])
	for length in 0 ..< len(vector) {
		_, err := decodeSealedEnvelope(vector[:length])
		assert(err != .None, fmt.tprintf("expected %d bytes to be refused", length))
		assert(testOpenAsBob(vector[:length], fields) != .None, "expected no truncated open")
	}
	_, err := decodeSealedEnvelope(vector[:len(vector) - 1])
	assert(err == .Truncated, fmt.tprintf("expected Truncated, got %v", err))
	_, err = decodeSealedEnvelope(vectorBuffer[:len(vector) + 1])
	assert(err == .TrailingBytes, fmt.tprintf("expected TrailingBytes, got %v", err))
	_, err = decodeSealedEnvelope(vectorBuffer[:SEALED_ENVELOPE_V1_MAX_BYTES + 1])
	assert(err == .TooLarge, fmt.tprintf("expected TooLarge, got %v", err))

	structureCase :: proc(vector: []u8, offset: int, value: u8) -> E2EEError {
		copied: [SEALED_ENVELOPE_V1_MAX_BYTES]u8
		data := copied[:len(vector)]
		copy(data, vector)
		data[offset] = value
		_, err := decodeSealedEnvelope(data)
		return err
	}
	assert(structureCase(vector, 0, 4) == .UnsupportedVersion, "version 4")
	assert(structureCase(vector, 0, 2) != .None, "a version 1 body read as version 2")
	assert(structureCase(vector, 0, 3) != .None, "a version 1 body read as version 3")
	assert(structureCase(vector, 1, 0) == .UnknownKind, "kind 0")
	assert(structureCase(vector, 1, 6) == .UnknownKind, "kind 6")
	assert(structureCase(vector, 34, 0) == .BadWrapCount, "zero wraps")
	assert(structureCase(vector, 34, 3) == .Truncated, "three wraps claimed")
	assert(structureCase(vector, 35, 2) == .BadWrapCount, "513 wraps")
	assert(structureCase(vector, 36, 0) == .BadRecipientUserID, "user ID 0")
	assert(structureCase(vector, 43, 0x80) == .BadRecipientUserID, "negative user ID")
	assert(structureCase(vector, 36 + 56, TEST_ALICE_ID) == .DuplicateRecipient, "duplicate")
	lengthOffset := SEALED_ENVELOPE_HEADER_SIZE + 2 * KEY_WRAP_SIZE + E2EE_NONCE_SIZE
	assert(structureCase(vector, lengthOffset, 0x11) == .Truncated, "a longer ciphertext")
	assert(structureCase(vector, lengthOffset, 0x0F) == .TrailingBytes, "a shorter one")

	// A consistent but impossible ciphertext length (not tag + 256k): shorten the body by 16.
	shortened: [SEALED_ENVELOPE_V1_MAX_BYTES]u8
	cut := lengthOffset + 4 + 16
	copy(shortened[:cut], vector[:cut])
	copy(shortened[cut:], vector[cut + 16:])
	endian.unchecked_put_u32le(shortened[lengthOffset:], 256)
	_, err = decodeSealedEnvelope(shortened[:len(vector) - 16])
	assert(err == .BadCiphertextLength, fmt.tprintf("expected BadCiphertextLength, got %v", err))
}

@(test)
testPaddingEveryLength :: proc(t: ^testing.T) {
	_ = t
	plaintext: [CHAT_MESSAGE_MAX_BYTES]u8
	for &value, index in plaintext {
		value = u8(index % 251 + 1)
	}
	padded: [CHAT_MESSAGE_MAX_BYTES + E2EE_PADDING_BLOCK]u8
	for length in 0 ..= CHAT_MESSAGE_MAX_BYTES {
		n, err := padPlaintext(plaintext[:length], padded[:])
		assert(err == .None, fmt.tprintf("length %d: %v", length, err))
		assert(n == paddedLength(length), "expected paddedLength")
		assert(n % E2EE_PADDING_BLOCK == 0 && n > length, "expected a whole number of blocks")
		assert(n - length <= E2EE_PADDING_BLOCK, "expected at most one block of padding")
		assert(padded[length] == 0x80, "expected the 0x80 marker")
		unpadded, unpadErr := unpadPlaintext(padded[:n])
		assert(unpadErr == .None, fmt.tprintf("length %d: %v", length, unpadErr))
		assert(string(unpadded) == string(plaintext[:length]), "expected the plaintext back")
	}
	assert(paddedLength(255) == 256 && paddedLength(256) == 512, "expected the block edges")

	_, err := padPlaintext(plaintext[:10], padded[:255])
	assert(err == .BufferTooSmall, "expected BufferTooSmall")

	bad: [512]u8
	_, err = unpadPlaintext(bad[:])
	assert(err == .BadPadding, "expected all zeros to fail")
	_, err = unpadPlaintext(nil)
	assert(err == .BadPadding, "expected empty input to fail")
	bad[100] = 0x80
	_, err = unpadPlaintext(bad[:])
	assert(err == .BadPadding, "expected a marker outside the last block to fail")
	_, err = unpadPlaintext(bad[:300])
	assert(err == .BadPadding, "expected a length that is not a block multiple to fail")
	bad[511] = 0x01
	bad[400] = 0x80
	_, err = unpadPlaintext(bad[:])
	assert(err == .BadPadding, "expected a non-zero byte after the marker to fail")
	bad[511] = 0x80
	unpadded, unpadErr := unpadPlaintext(bad[:])
	assert(unpadErr == .None && len(unpadded) == 511, "expected the last 0x80 as the marker")
}

@(test)
testDirectMessagePlaintextCBOR :: proc(t: ^testing.T) {
	_ = t
	content: [CHAT_MESSAGE_MAX_BYTES + 1]u8
	for &value in content {
		value = 'x'
	}
	buffer: [DIRECT_MESSAGE_PLAINTEXT_MAX_SIZE + 1]u8
	// The plaintext without attachments (protocol 27 added the optional key).
	ContentOnly :: struct {
		content: string,
	}
	for length in ([?]int{1, 23, 24, 255, 256, CHAT_MESSAGE_MAX_BYTES}) {
		text := string(content[:length])
		n, ok := encodeSealedDirectMessagePlaintext(text, buffer[:])
		assert(ok, fmt.tprintf("expected %d bytes to encode", length))
		marshalled, marshalErr := cbor.marshal(ContentOnly{content = text})
		defer delete(marshalled)
		assert(marshalErr == nil, "expected core:encoding/cbor to encode")
		assert(
			string(buffer[:n]) == string(marshalled),
			fmt.tprintf("length %d: expected the canonical CBOR", length),
		)
		decoded, err := decodeSealedDirectMessagePlaintext(buffer[:n])
		defer SealedDirectMessagePlaintext_deinit(&decoded)
		assert(err == .None && decoded.content == text, "expected the content back")
	}
	_, ok := encodeSealedDirectMessagePlaintext("", buffer[:])
	assert(!ok, "expected empty content to be refused")
	_, ok = encodeSealedDirectMessagePlaintext(string(content[:]), buffer[:])
	assert(!ok, "expected CHAT_MESSAGE_MAX_BYTES + 1 to be refused")
	_, ok = encodeSealedDirectMessagePlaintext("\xff\xfe", buffer[:])
	assert(!ok, "expected invalid UTF-8 to be refused")
	_, ok = encodeSealedDirectMessagePlaintext("hello", buffer[:5])
	assert(!ok, "expected a short buffer to be refused")

	// Later fields are ignored by this decoder.
	Later :: struct {
		content: string,
		replyTo: int,
	}
	later, laterErr := cbor.marshal(Later{content = "with a reply", replyTo = 77})
	defer delete(later)
	assert(laterErr == nil, "expected the later plaintext to encode")
	decoded, err := decodeSealedDirectMessagePlaintext(later)
	defer SealedDirectMessagePlaintext_deinit(&decoded)
	assert(err == .None && decoded.content == "with a reply", "expected unknown keys ignored")

	empty, emptyErr := cbor.marshal(ContentOnly{})
	defer delete(empty)
	assert(emptyErr == nil, "expected the empty plaintext to encode")
	_, err = decodeSealedDirectMessagePlaintext(empty)
	assert(err == .BadPlaintext, "expected empty content to be refused")
	garbage := [?]u8{0xFF, 0x00, 0x13}
	_, err = decodeSealedDirectMessagePlaintext(garbage[:])
	assert(err == .BadPlaintext, "expected garbage to be refused")

	// The strict reader. "content" is 67 63 6F 6E 74 65 6E 74; 61 'a' is the text "a".
	accepted := [?][]u8 {
		// Unknown keys before content, with nested arrays, maps, tags, floats and simple values.
		{
			0xA3,
			0x62, 'r', 'e', 0x82, 0x01, 0xA1, 0x61, 'k', 0xC1, 0x1A, 0, 0, 0, 1,
			0x62, 'f', 'l', 0xFB, 0, 0, 0, 0, 0, 0, 0, 0,
			0x67, 'c', 'o', 'n', 't', 'e', 'n', 't', 0x61, 'a',
		},
		{0xA2, 0x67, 'c', 'o', 'n', 't', 'e', 'n', 't', 0x61, 'a', 0x61, 'z', 0xF5},
	}
	for data, index in accepted {
		decodedCase, caseErr := decodeSealedDirectMessagePlaintext(data)
		defer SealedDirectMessagePlaintext_deinit(&decodedCase)
		assert(caseErr == .None && decodedCase.content == "a", fmt.tprintf("case %d", index))
	}
	refused := [?][]u8 {
		// A repeated key.
		{
			0xA2,
			0x67, 'c', 'o', 'n', 't', 'e', 'n', 't', 0x61, 'a',
			0x67, 'c', 'o', 'n', 't', 'e', 'n', 't', 0x61, 'b',
		},
		// Trailing bytes after the map.
		{0xA1, 0x67, 'c', 'o', 'n', 't', 'e', 'n', 't', 0x61, 'a', 0x00},
		// An indefinite-length map, and an indefinite-length text.
		{0xBF, 0x67, 'c', 'o', 'n', 't', 'e', 'n', 't', 0x61, 'a', 0xFF},
		{0xA1, 0x67, 'c', 'o', 'n', 't', 'e', 'n', 't', 0x7F, 0x61, 'a', 0xFF},
		// content as bytes, and as an integer.
		{0xA1, 0x67, 'c', 'o', 'n', 't', 'e', 'n', 't', 0x41, 'a'},
		{0xA1, 0x67, 'c', 'o', 'n', 't', 'e', 'n', 't', 0x01},
		// No content, a non-text key, a short text, and an array at the top.
		{0xA1, 0x61, 'z', 0x61, 'a'},
		{0xA1, 0x01, 0x61, 'a'},
		{0xA1, 0x67, 'c', 'o', 'n', 't', 'e', 'n', 't', 0x62, 'a'},
		{0x81, 0x61, 'a'},
		// An unknown value nested past the depth limit, and a huge claimed array.
		{0xA1, 0x61, 'z', 0x81, 0x81, 0x81, 0x81, 0x81, 0x81, 0x81, 0x81, 0x81, 0x00},
		{0xA1, 0x61, 'z', 0x9B, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF},
		// More keys than CBOR_PLAINTEXT_MAX_KEYS.
		{0xB1},
		// A reserved additional-information value.
		{0xA1, 0x67, 'c', 'o', 'n', 't', 'e', 'n', 't', 0x7C},
	}
	for data, index in refused {
		_, caseErr := decodeSealedDirectMessagePlaintext(data)
		assert(caseErr == .BadPlaintext, fmt.tprintf("expected case %d refused", index))
	}
}

@(test)
testDirectMessageSealOpenAndServerCheck :: proc(t: ^testing.T) {
	_ = t
	fields := testDirectMessageFields()
	alice := testUser("alice", TEST_ALICE_ID)
	aliceKeys := testEncryptionKeyPair("alice")
	bobKeys := testEncryptionKeyPair("bob")
	carolKeys := testEncryptionKeyPair("carol")
	aliceKEM := testKEMKey("alice")
	bobKEM := testKEMKey("bob")
	buffer: [SEALED_DIRECT_MESSAGE_ENVELOPE_MAX_BYTES]u8

	n, err := sealDirectMessage(
		fields,
		"ünïcödé ✓",
		{
			{fields.senderUserID, aliceKeys.publicKey, &aliceKEM.encapsulation},
			{fields.recipientUserID, bobKeys.publicKey, &bobKEM.encapsulation},
		},
		alice.privateKey,
		buffer[:],
	)
	assert(err == .None, fmt.tprintf("expected the message to seal, got %v", err))
	assert(verifyDirectMessageEnvelope(buffer[:n], fields) == .None, "expected the server check")
	assert(buffer[0] == SEALED_ENVELOPE_V3_VERSION, "expected a version 3 envelope")
	assert(n == sealedEnvelopeV3Size(2, 22), fmt.tprintf("expected the v3 size, got %d", n))
	for reader in ([?]struct {
			id:   int,
			keys: EncryptionKeyPair,
			kem:  ^TestKEMKey,
		}{{TEST_ALICE_ID, aliceKeys, aliceKEM}, {TEST_BOB_ID, bobKeys, bobKEM}}) {
		opened, openErr := openDirectMessage(
			buffer[:n],
			fields,
			reader.id,
			reader.keys,
			ownKEMKey = &reader.kem.decapsulation,
		)
		defer SealedDirectMessagePlaintext_deinit(&opened)
		assert(openErr == .None && opened.content == "ünïcödé ✓", "expected both sides to open")
	}
	_, err = openDirectMessage(
		buffer[:n],
		fields,
		TEST_CAROL_ID,
		carolKeys,
		ownKEMKey = &testKEMKey("carol").decapsulation,
	)
	assert(err == .NoWrapForRecipient, fmt.tprintf("expected no wrap for carol, got %v", err))
	_, err = openDirectMessage(buffer[:n], fields, TEST_BOB_ID, bobKeys)
	assert(err == .MissingKEMKey, fmt.tprintf("expected no ML-KEM key to fail, got %v", err))

	// A DirectMessage envelope with a third wrap, or without the sender's, is refused by both
	// the server and the reader, even with a valid signature.
	aad := makeDirectMessageAAD(fields)
	plaintext: [DIRECT_MESSAGE_PLAINTEXT_MAX_SIZE]u8
	plaintextLength, _ := encodeSealedDirectMessagePlaintext("sneaky", plaintext[:])
	badSets := [2][]EnvelopeRecipient {
		{
			testRecipient("alice", TEST_ALICE_ID),
			testRecipient("bob", TEST_BOB_ID),
			testRecipient("carol", TEST_CAROL_ID),
		},
		{testRecipient("bob", TEST_BOB_ID), testRecipient("carol", TEST_CAROL_ID)},
	}
	for recipients, index in badSets {
		n, err = sealEnvelopeV2(
			.DirectMessage,
			aad[:],
			plaintext[:plaintextLength],
			recipients,
			alice.privateKey,
			buffer[:],
		)
		assert(err == .None, "expected the generic sealer to accept the set")
		serverErr := verifyDirectMessageEnvelope(buffer[:n], fields)
		assert(serverErr == .WrongRecipients, fmt.tprintf("set %d: %v", index, serverErr))
		_, openErr := openDirectMessage(
			buffer[:n],
			fields,
			TEST_BOB_ID,
			bobKeys,
			ownKEMKey = &bobKEM.decapsulation,
		)
		assert(openErr == .WrongRecipients, fmt.tprintf("set %d: %v", index, openErr))
	}

	toSelf := fields
	toSelf.recipientUserID = TEST_ALICE_ID
	_, err = sealDirectMessage(
		toSelf,
		"me",
		{
			{toSelf.senderUserID, aliceKeys.publicKey, &aliceKEM.encapsulation},
			{toSelf.recipientUserID, aliceKeys.publicKey, &aliceKEM.encapsulation},
		},
		alice.privateKey,
		buffer[:],
	)
	assert(err == .WrongRecipients, fmt.tprintf("expected no message to self, got %v", err))
	_, err = sealDirectMessage(
		fields,
		"",
		{
			{fields.senderUserID, aliceKeys.publicKey, &aliceKEM.encapsulation},
			{fields.recipientUserID, bobKeys.publicKey, &bobKEM.encapsulation},
		},
		alice.privateKey,
		buffer[:],
	)
	assert(err == .BadPlaintext, fmt.tprintf("expected empty content refused, got %v", err))
}

@(test)
testPlaintextRoomMessageSignature :: proc(t: ^testing.T) {
	_ = t
	alice := testUser("alice", TEST_ALICE_ID)
	bob := testUser("bob", TEST_BOB_ID)
	label := testLabel("haychat-e2ee-test-room-plain-client-message-id")
	fields := PlaintextRoomMessageFields {
		serverIdentityPublicKey = testServerPublicKey(),
		roomID                  = TEST_ROOM_ID,
		senderUserID            = TEST_ALICE_ID,
	}
	copy(fields.clientMessageID[:], label[:CLIENT_MESSAGE_ID_SIZE])
	signature, ok := signPlaintextRoomMessage(fields, "room hello", alice.privateKey)
	assert(ok, "expected the room message to sign")
	assert(
		testHexEqual(signature[:], KAT_ROOM_PLAIN_SIGNATURE),
		"expected the vector signature",
	)
	assert(
		verifyPlaintextRoomMessage(fields, "room hello", alice.publicKey, signature),
		"expected the signature to verify",
	)
	changes: [4]PlaintextRoomMessageFields
	for &change in changes {
		change = fields
	}
	changes[0].serverIdentityPublicKey = bob.publicKey
	changes[1].roomID = TEST_ROOM_ID + 1
	changes[2].senderUserID = TEST_BOB_ID
	changes[3].clientMessageID[5] ~= 0x01
	for change, index in changes {
		assert(
			!verifyPlaintextRoomMessage(change, "room hello", alice.publicKey, signature),
			fmt.tprintf("expected changed field %d to fail", index),
		)
	}
	assert(
		!verifyPlaintextRoomMessage(fields, "room hellO", alice.publicKey, signature),
		"expected changed content to fail",
	)
	assert(
		!verifyPlaintextRoomMessage(fields, "room hello", bob.publicKey, signature),
		"expected another sender key to fail",
	)
	// A direct message's signature over the same bytes is not a room message's.
	directFields := PlaintextDirectMessageFields {
		serverIdentityPublicKey = fields.serverIdentityPublicKey,
		senderUserID            = TEST_ALICE_ID,
		recipientUserID         = TEST_ROOM_ID,
		clientMessageID         = fields.clientMessageID,
	}
	directSignature, directOK := signPlaintextDirectMessage(
		directFields,
		"room hello",
		alice.privateKey,
	)
	assert(directOK, "expected the direct message to sign")
	assert(
		!verifyPlaintextRoomMessage(fields, "room hello", alice.publicKey, directSignature),
		"expected a direct message signature refused",
	)
	unset := fields
	unset.clientMessageID = {}
	_, ok = signPlaintextRoomMessage(unset, "room hello", alice.privateKey)
	assert(!ok, "expected an unset client message ID to be refused")
	assert(
		!verifyPlaintextRoomMessage(unset, "room hello", alice.publicKey, signature),
		"expected an unset client message ID never to verify",
	)
	_, ok = signPlaintextRoomMessage(fields, "", alice.privateKey)
	assert(!ok, "expected empty content to be refused")
	long: [CHAT_MESSAGE_MAX_BYTES + 1]u8
	_, ok = signPlaintextRoomMessage(fields, string(long[:]), alice.privateKey)
	assert(!ok, "expected over-long content to be refused")
}

@(private = "file")
testPlaintextFields :: proc() -> PlaintextDirectMessageFields {
	label := testLabel("haychat-e2ee-test-plain-client-message-id")
	fields := PlaintextDirectMessageFields {
		serverIdentityPublicKey = testServerPublicKey(),
		senderUserID            = TEST_ALICE_ID,
		recipientUserID         = TEST_BOB_ID,
	}
	copy(fields.clientMessageID[:], label[:CLIENT_MESSAGE_ID_SIZE])
	return fields
}

@(test)
testPlaintextFallbackSignature :: proc(t: ^testing.T) {
	_ = t
	alice := testUser("alice", TEST_ALICE_ID)
	bob := testUser("bob", TEST_BOB_ID)
	fields := testPlaintextFields()
	signature, ok := signPlaintextDirectMessage(fields, "plain hello", alice.privateKey)
	assert(ok, "expected the fallback to sign")
	assert(testHexEqual(signature[:], KAT_PLAIN_SIGNATURE), "expected the vector signature")
	assert(
		verifyPlaintextDirectMessage(fields, "plain hello", alice.publicKey, signature),
		"expected the signature to verify",
	)

	changes: [4]PlaintextDirectMessageFields
	for &change in changes {
		change = fields
	}
	changes[0].serverIdentityPublicKey = bob.publicKey
	changes[1].senderUserID = TEST_CAROL_ID
	changes[2].recipientUserID = TEST_CAROL_ID
	changes[3].clientMessageID[3] ~= 0x10
	for change, index in changes {
		assert(
			!verifyPlaintextDirectMessage(change, "plain hello", alice.publicKey, signature),
			fmt.tprintf("expected changed field %d to fail", index),
		)
	}
	assert(
		!verifyPlaintextDirectMessage(fields, "plain hellO", alice.publicKey, signature),
		"expected changed content to fail",
	)
	assert(
		!verifyPlaintextDirectMessage(fields, "plain hello", bob.publicKey, signature),
		"expected another sender key to fail",
	)
	flipped := signature
	flipped[63] ~= 0x01
	assert(
		!verifyPlaintextDirectMessage(fields, "plain hello", alice.publicKey, flipped),
		"expected a flipped signature bit to fail",
	)
	_, ok = signPlaintextDirectMessage(fields, "", alice.privateKey)
	assert(!ok, "expected empty content to be refused")
	long: [CHAT_MESSAGE_MAX_BYTES + 1]u8
	_, ok = signPlaintextDirectMessage(fields, string(long[:]), alice.privateKey)
	assert(!ok, "expected over-long content to be refused")
	longest, longestOK := signPlaintextDirectMessage(
		fields,
		string(long[:CHAT_MESSAGE_MAX_BYTES]),
		alice.privateKey,
	)
	assert(longestOK, "expected CHAT_MESSAGE_MAX_BYTES of content to sign")
	assert(
		verifyPlaintextDirectMessage(
			fields,
			string(long[:CHAT_MESSAGE_MAX_BYTES]),
			alice.publicKey,
			longest,
		),
		"expected the longest message to verify",
	)
}

@(private = "file")
testChainKey0 :: proc() -> ChainKey {
	return ChainKey(testLabel("haychat-e2ee-test-chain-key-0"))
}

@(test)
testSenderChainVectors :: proc(t: ^testing.T) {
	_ = t
	chainKey0 := testChainKey0()
	messageKey0 := deriveSenderMessageKey(chainKey0)
	assert(testHexEqual(messageKey0[:], KAT_CHAIN_MESSAGE_KEY_0), "expected messageKey_0")
	chainKey1 := advanceSenderChainKey(chainKey0)
	assert(testHexEqual(chainKey1[:], KAT_CHAIN_KEY_1), "expected chainKey_1")
	expected := [?]struct {
		index: u32,
		hex:   string,
	}{{0, KAT_CHAIN_MESSAGE_KEY_0}, {1, KAT_CHAIN_MESSAGE_KEY_1}, {5, KAT_CHAIN_MESSAGE_KEY_5},
		{999, KAT_CHAIN_MESSAGE_KEY_999}}
	for vector in expected {
		key, ok := deriveSenderChainMessageKey(chainKey0, 0, vector.index)
		assert(ok, fmt.tprintf("expected index %d to derive", vector.index))
		assert(testHexEqual(key[:], vector.hex), fmt.tprintf("index %d vector", vector.index))
	}
	// From a later start: chainKey_1 at index 1 reaches index 5 too.
	key5, ok := deriveSenderChainMessageKey(chainKey1, 1, 5)
	assert(ok && testHexEqual(key5[:], KAT_CHAIN_MESSAGE_KEY_5), "expected a later start")
}

@(test)
testSenderChainRandomAccessEqualsStepping :: proc(t: ^testing.T) {
	_ = t
	chain := SenderChain {
		startKey   = testChainKey0(),
		currentKey = testChainKey0(),
		createdAt  = TEST_CREATED_AT,
	}
	stepped: [SENDER_CHAIN_MAX_MESSAGES]MessageKey
	for expectedIndex in 0 ..< SENDER_CHAIN_MAX_MESSAGES {
		index, key, ok := SenderChain_nextMessageKey(&chain)
		assert(ok && int(index) == expectedIndex, fmt.tprintf("step %d", expectedIndex))
		stepped[index] = key
	}
	_, _, ok := SenderChain_nextMessageKey(&chain)
	assert(!ok, "expected the chain to end after SENDER_CHAIN_MAX_MESSAGES")
	assert(SenderChain_needsReplacement(chain, TEST_CREATED_AT), "expected a used-up chain")

	samples := [?]u32{0, 1, 2, 7, 100, 499, 500, 998, 999}
	for index in samples {
		key, derived := deriveSenderChainMessageKey(testChainKey0(), 0, index)
		assert(derived && key == stepped[index], fmt.tprintf("index %d from chainKey_0", index))
	}
	// From a distribution that starts at index 10.
	chainKey10 := testChainKey0()
	for _ in 0 ..< 10 {
		chainKey10 = advanceSenderChainKey(chainKey10)
	}
	for index in u32(10) ..< 20 {
		key, derived := deriveSenderChainMessageKey(chainKey10, 10, index)
		assert(derived && key == stepped[index], fmt.tprintf("index %d from chainKey_10", index))
	}
	_, derivedOK := deriveSenderChainMessageKey(chainKey10, 10, 9)
	assert(!derivedOK, "expected an index before the start to be refused")
	_, derivedOK = deriveSenderChainMessageKey(testChainKey0(), 0, SENDER_CHAIN_MAX_MESSAGES)
	assert(!derivedOK, "expected the cap to be refused")

	fresh, created := SenderChain_create(TEST_CREATED_AT)
	defer SenderChain_wipe(&fresh)
	assert(created && fresh.startKey == fresh.currentKey, "expected a new chain at index 0")
	assert(fresh.chainID != ChainID{}, "expected a random chain ID")
	assert(!SenderChain_needsReplacement(fresh, TEST_CREATED_AT), "expected a fresh chain")
	assert(
		!SenderChain_needsReplacement(fresh, TEST_CREATED_AT + SENDER_CHAIN_MAX_AGE_SECONDS - 1),
		"expected a chain just under seven days old to be kept",
	)
	assert(
		SenderChain_needsReplacement(fresh, TEST_CREATED_AT + SENDER_CHAIN_MAX_AGE_SECONDS),
		"expected a seven-day-old chain to be replaced",
	)
	assert(SenderChain_needsReplacement(fresh, TEST_CREATED_AT - 1), "expected a clock jump")
}

@(private = "file")
testRoomContext :: proc() -> RoomMessageContext {
	label := testLabel("haychat-e2ee-test-room-client-message-id")
	roomContext := RoomMessageContext {
		serverIdentityPublicKey = testServerPublicKey(),
		roomID                  = TEST_ROOM_ID,
		senderUserID            = TEST_ALICE_ID,
	}
	copy(roomContext.clientMessageID[:], label[:CLIENT_MESSAGE_ID_SIZE])
	return roomContext
}

@(private = "file")
testRoomHeader :: proc() -> RoomMessageHeader {
	label := testLabel("haychat-e2ee-test-chain-id")
	header := RoomMessageHeader {
		epoch = 3,
		index = 5,
	}
	copy(header.chainID[:], label[:CHAIN_ID_SIZE])
	return header
}

@(private = "file")
testOpenRoomMessage :: proc(
	data: []u8,
	roomContext: RoomMessageContext,
	senderKey: IdentityPublicKeyBytes,
	messageKey: MessageKey,
) -> E2EEError {
	message, err := decodeSealedRoomMessage(data)
	if err != .None {
		return err
	}
	buffer: [SEALED_ROOM_MESSAGE_MAX_BYTES]u8
	_, err = openRoomMessage(message, roomContext, senderKey, messageKey, buffer[:])
	return err
}

@(test)
testRoomMessageVectorAndTampering :: proc(t: ^testing.T) {
	_ = t
	alice := testUser("alice", TEST_ALICE_ID)
	bob := testUser("bob", TEST_BOB_ID)
	roomContext := testRoomContext()
	header := testRoomHeader()
	messageKey, _ := deriveSenderChainMessageKey(testChainKey0(), 0, header.index)
	plaintext: [DIRECT_MESSAGE_PLAINTEXT_MAX_SIZE]u8
	plaintextLength, _ := encodeSealedDirectMessagePlaintext("hi room", plaintext[:])
	nonceLabel := testLabel("haychat-e2ee-test-room-nonce")
	nonce: E2EENonce
	copy(nonce[:], nonceLabel[:E2EE_NONCE_SIZE])

	buffer: [SEALED_ROOM_MESSAGE_MAX_BYTES]u8
	n, err := sealRoomMessageWithNonce(
		roomContext,
		header,
		messageKey,
		plaintext[:plaintextLength],
		alice.privateKey,
		nonce,
		buffer[:],
	)
	assert(err == .None, fmt.tprintf("expected the vector to seal, got %v", err))
	assert(testHexEqual(buffer[:n], KAT_ROOM_MESSAGE_V2), fmt.tprintf("got %x", buffer[:n]))
	n, err = sealRoomMessageWithNonce(
		roomContext,
		header,
		messageKey,
		plaintext[:plaintextLength],
		alice.privateKey,
		nonce,
		buffer[:],
		SEALED_ROOM_MESSAGE_V1_VERSION,
	)
	assert(err == .None, fmt.tprintf("expected the version 1 vector to seal, got %v", err))
	assert(testHexEqual(buffer[:n], KAT_ROOM_MESSAGE), fmt.tprintf("got %x", buffer[:n]))

	testRoomMessageVector(KAT_ROOM_MESSAGE, SEALED_ROOM_MESSAGE_V1_VERSION)
	testRoomMessageVector(KAT_ROOM_MESSAGE_V2, SEALED_ROOM_MESSAGE_VERSION)

	badHeader := header
	badHeader.index = SENDER_CHAIN_MAX_MESSAGES
	_, err = sealRoomMessage(roomContext, badHeader, messageKey, {'x'}, alice.privateKey, buffer[:])
	assert(err == .BadIndex, fmt.tprintf("expected BadIndex, got %v", err))
	badHeader = header
	badHeader.epoch = 0
	_, err = sealRoomMessage(roomContext, badHeader, messageKey, {'x'}, alice.privateKey, buffer[:])
	assert(err == .BadEpoch, fmt.tprintf("expected BadEpoch, got %v", err))
}

// The vector of one version: it opens, and nothing about it can be changed.
@(private = "file")
testRoomMessageVector :: proc(hex: string, version: u8) {
	alice := testUser("alice", TEST_ALICE_ID)
	bob := testUser("bob", TEST_BOB_ID)
	roomContext := testRoomContext()
	header := testRoomHeader()
	messageKey, _ := deriveSenderChainMessageKey(testChainKey0(), 0, header.index)
	vectorBuffer: [SEALED_ROOM_MESSAGE_MAX_BYTES + 1]u8
	vector := testHex(hex, vectorBuffer[:])
	message, decodeErr := decodeSealedRoomMessage(vector)
	assert(decodeErr == .None && message.header == header, "expected the vector header")
	assert(message.version == version, fmt.tprintf("expected version %d", version))
	if version == SEALED_ROOM_MESSAGE_VERSION {
		assert(
			message.commitment == messageKeyCommitment(messageKey),
			"expected the commitment to the message key",
		)
	}
	opened: [SEALED_ROOM_MESSAGE_MAX_BYTES]u8
	result, openErr := openRoomMessage(message, roomContext, alice.publicKey, messageKey, opened[:])
	assert(openErr == .None, fmt.tprintf("expected the vector to open, got %v", openErr))
	decoded, plainErr := decodeSealedDirectMessagePlaintext(result)
	defer SealedDirectMessagePlaintext_deinit(&decoded)
	assert(plainErr == .None && decoded.content == "hi room", "expected the room plaintext")
	assert(
		verifyRoomMessageSignature(message, roomContext, alice.publicKey) == .None,
		"expected the server's signature check",
	)

	// Every flipped byte fails.
	for index in 0 ..< len(vector) {
		vector[index] ~= 0x02
		tamperErr := testOpenRoomMessage(vector, roomContext, alice.publicKey, messageKey)
		vector[index] ~= 0x02
		assert(tamperErr != .None, fmt.tprintf("byte %d opened", index))
	}
	// Every AAD field the reader supplies is bound.
	contexts: [4]RoomMessageContext
	for &changed in contexts {
		changed = roomContext
	}
	contexts[0].serverIdentityPublicKey = bob.publicKey
	contexts[1].roomID += 1
	contexts[2].senderUserID = TEST_BOB_ID
	contexts[3].clientMessageID[0] ~= 0x01
	for changed, index in contexts {
		changedErr := testOpenRoomMessage(vector, changed, alice.publicKey, messageKey)
		assert(changedErr == .BadSignature, fmt.tprintf("context %d: %v", index, changedErr))
	}
	// The epoch, chain and index travel in the message: changing them breaks the signature.
	for offset in ([?]int{1, 9, 25}) {
		vector[offset] ~= 0x01
		changedErr := testOpenRoomMessage(vector, roomContext, alice.publicKey, messageKey)
		vector[offset] ~= 0x01
		assert(changedErr == .BadSignature, fmt.tprintf("offset %d: %v", offset, changedErr))
	}
	wrongSigner := testOpenRoomMessage(vector, roomContext, bob.publicKey, messageKey)
	assert(wrongSigner == .BadSignature, "expected another member's key to fail")
	otherKey, _ := deriveSenderChainMessageKey(testChainKey0(), 0, header.index + 1)
	wrongKey := testOpenRoomMessage(vector, roomContext, alice.publicKey, otherKey)
	// Version 2 says so before the body is opened.
	wanted: E2EEError =
		version == SEALED_ROOM_MESSAGE_VERSION ? .BadKeyCommitment : .BadCiphertext
	assert(wrongKey == wanted, fmt.tprintf("expected %v, got %v", wanted, wrongKey))

	// Structure.
	for length in 0 ..< len(vector) {
		_, lengthErr := decodeSealedRoomMessage(vector[:length])
		assert(lengthErr != .None, fmt.tprintf("expected %d bytes to be refused", length))
	}
	_, err := decodeSealedRoomMessage(vectorBuffer[:len(vector) + 1])
	assert(err == .TrailingBytes, fmt.tprintf("expected TrailingBytes, got %v", err))
	for other in ([2]u8{0, 3}) {
		vector[0] = other
		_, err = decodeSealedRoomMessage(vector)
		assert(err == .UnsupportedVersion, fmt.tprintf("expected version %d refused", other))
	}
	// One version read as the other: the fields are elsewhere, and the version byte is signed.
	vector[0] = 3 - version
	assert(
		testOpenRoomMessage(vector, roomContext, alice.publicKey, messageKey) != .None,
		"expected the other version's byte to be refused",
	)
	vector[0] = version

	endian.unchecked_put_u32le(vector[25:29], SENDER_CHAIN_MAX_MESSAGES)
	_, err = decodeSealedRoomMessage(vector)
	assert(err == .BadIndex, fmt.tprintf("expected a decoded BadIndex, got %v", err))
}

// What a client keeps of a message it opened (#85): the signed bytes and the message key open it
// again, without the wraps or the chain (testDirectMessageEvidenceVectors has the rest of the
// direct ones). Every version stays readable, and one this build does not know is refused.
@(test)
testStoredEvidenceOfEveryVersion :: proc(t: ^testing.T) {
	_ = t
	fields := testDirectMessageFields()
	directKeys := [3]string {
		"haychat-e2ee-test-dm-message-key",
		"haychat-e2ee-test-dm-v2-message-key",
		"haychat-e2ee-test-dm-v3-message-key",
	}
	for hexEnvelope, index in ([3]string{KAT_DM_ENVELOPE, KAT_DM_V2_ENVELOPE, KAT_DM_V3_ENVELOPE}) {
		buffer: [SEALED_DIRECT_MESSAGE_ENVELOPE_MAX_BYTES]u8
		evidence, ok := directMessageEvidence(testHex(hexEnvelope, buffer[:]))
		assert(ok, fmt.tprintf("expected evidence of version %d", index + 1))
		messageKey := MessageKey(testLabel(directKeys[index]))
		for length in 0 ..< len(evidence) {
			_, err := openDirectMessageEvidence(evidence[:length], fields, messageKey)
			assert(err != .None, fmt.tprintf("version %d opened with %d bytes", index + 1, length))
		}
		for other in ([2]u8{0, SEALED_ENVELOPE_V3_VERSION + 1}) {
			evidence[0] = other
			_, err := openDirectMessageEvidence(evidence, fields, messageKey)
			assert(err == .UnsupportedVersion, fmt.tprintf("envelope version %d: %v", other, err))
			_, ok = directMessageEvidence(evidence)
			assert(!ok, fmt.tprintf("expected no evidence of envelope version %d", other))
		}
	}

	alice := testUser("alice", TEST_ALICE_ID)
	bob := testUser("bob", TEST_BOB_ID)
	roomContext := testRoomContext()
	header := testRoomHeader()
	messageKey, _ := deriveSenderChainMessageKey(testChainKey0(), 0, header.index)
	otherKey, _ := deriveSenderChainMessageKey(testChainKey0(), 0, header.index + 1)
	open :: proc(
		data: []u8,
		roomContext: RoomMessageContext,
		sender: IdentityPublicKeyBytes,
		messageKey: MessageKey,
		wanted: E2EEError,
		loc := #caller_location,
	) {
		opened, err := openRoomMessageEvidence(data, roomContext, sender, messageKey)
		defer SealedDirectMessagePlaintext_deinit(&opened)
		assert(err == wanted, fmt.tprintf("version %d: %v, not %v", data[0], err, wanted), loc)
		assert((opened.content == "hi room") == (wanted == .None), "expected the room's text", loc)
	}
	for hexMessage in ([2]string{KAT_ROOM_MESSAGE, KAT_ROOM_MESSAGE_V2}) {
		buffer: [SEALED_ROOM_MESSAGE_MAX_BYTES]u8
		vector := testHex(hexMessage, buffer[:])
		open(vector, roomContext, alice.publicKey, messageKey, .None)
		otherRoom := roomContext
		otherRoom.roomID += 1
		open(vector, otherRoom, alice.publicKey, messageKey, .BadSignature)
		open(vector, roomContext, bob.publicKey, messageKey, .BadSignature)
		// Version 2 commits to its key.
		wanted: E2EEError =
			vector[0] == SEALED_ROOM_MESSAGE_VERSION ? .BadKeyCommitment : .BadCiphertext
		open(vector, roomContext, alice.publicKey, otherKey, wanted)
		vector[0] = SEALED_ROOM_MESSAGE_VERSION + 1
		open(vector, roomContext, alice.publicKey, messageKey, .UnsupportedVersion)
	}
	free_all(context.temp_allocator)
}

// A sender who signs a body without valid padding: the reader's strict unpad refuses it.
@(test)
testRoomMessageBadPaddingIsRefused :: proc(t: ^testing.T) {
	_ = t
	alice := testUser("alice", TEST_ALICE_ID)
	roomContext := testRoomContext()
	header := testRoomHeader()
	messageKey, _ := deriveSenderChainMessageKey(testChainKey0(), 0, header.index)
	aad := makeRoomMessageAAD(roomContext, header)

	data: [SEALED_ROOM_MESSAGE_HEADER_SIZE + 256 + E2EE_TAG_SIZE + AUTH_SIGNATURE_SIZE]u8
	data[0] = SEALED_ROOM_MESSAGE_VERSION
	endian.unchecked_put_u64le(data[1:9], u64(header.epoch))
	copy(data[9:25], header.chainID[:])
	endian.unchecked_put_u32le(data[25:29], header.index)
	commitment := messageKeyCommitment(messageKey)
	copy(data[29:61], commitment[:])
	endian.unchecked_put_u32le(data[85:89], 256 + E2EE_TAG_SIZE)
	body := data[89:89 + 256]
	for &value in body {
		value = 'A' // no 0x80 marker
	}
	ctx: chacha20poly1305.Context
	keyCopy := messageKey
	chacha20poly1305.init_xchacha(&ctx, keyCopy[:])
	chacha20poly1305.seal(&ctx, body, data[89 + 256:89 + 256 + 16], data[61:85], aad[:], body)
	chacha20poly1305.reset(&ctx)
	testResign(data[:], ROOM_MESSAGE_SIGNATURE_DOMAIN, aad[:], alice.privateKey)
	err := testOpenRoomMessage(data[:], roomContext, alice.publicKey, messageKey)
	assert(err == .BadPadding, fmt.tprintf("expected BadPadding, got %v", err))
}

// A room message whose signed bytes commit to another key than the one the reader's chain gives
// is not opened, although the signature, the body and the padding are all right.
@(test)
testRoomMessageKeyCommitment :: proc(t: ^testing.T) {
	_ = t
	alice := testUser("alice", TEST_ALICE_ID)
	roomContext := testRoomContext()
	header := testRoomHeader()
	messageKey, _ := deriveSenderChainMessageKey(testChainKey0(), 0, header.index)
	otherKey, _ := deriveSenderChainMessageKey(testChainKey0(), 0, header.index + 1)
	aad := makeRoomMessageAAD(roomContext, header)
	buffer: [SEALED_ROOM_MESSAGE_MAX_BYTES]u8
	vector := testHex(KAT_ROOM_MESSAGE_V2, buffer[:])
	resign :: proc(data: []u8, commitment: KeyCommitment, aad: []u8) {
		commitment := commitment
		copy(data[29:61], commitment[:])
		testResign(
			data,
			ROOM_MESSAGE_SIGNATURE_DOMAIN,
			aad,
			testUser("alice", TEST_ALICE_ID).privateKey,
		)
	}
	resign(vector, messageKeyCommitment(otherKey), aad[:])
	message, decodeErr := decodeSealedRoomMessage(vector)
	assert(decodeErr == .None, "expected the changed message to decode")
	assert(
		verifyRoomMessageSignature(message, roomContext, alice.publicKey) == .None,
		"expected the sender's signature over the wrong commitment",
	)
	opened: [SEALED_ROOM_MESSAGE_MAX_BYTES]u8
	_, err := openRoomMessage(message, roomContext, alice.publicKey, messageKey, opened[:])
	assert(err == .BadKeyCommitment, fmt.tprintf("expected BadKeyCommitment, got %v", err))
	assert(opened == {}, "expected no text after a refused key")
	_, err = openRoomMessage(message, roomContext, alice.publicKey, otherKey, opened[:])
	assert(err == .BadCiphertext, fmt.tprintf("expected the committed key to fail, got %v", err))

	// The right commitment again: the message opens.
	resign(vector, messageKeyCommitment(messageKey), aad[:])
	assert(
		testOpenRoomMessage(vector, roomContext, alice.publicKey, messageKey) == .None,
		"expected the message to open with its own commitment",
	)
}

@(test)
testSenderKeyDistribution :: proc(t: ^testing.T) {
	_ = t
	alice := testUser("alice", TEST_ALICE_ID)
	names := [3]string{"alice", "bob", "carol"}
	ids := [3]int{TEST_ALICE_ID, TEST_BOB_ID, TEST_CAROL_ID}
	recipients: [3]EnvelopeRecipient
	for name, index in names {
		recipients[index] = testRecipient(name, ids[index])
	}
	aadFields := RoomKeyAADFields {
		serverIdentityPublicKey = testServerPublicKey(),
		roomID                  = TEST_ROOM_ID,
		epoch                   = 4,
		senderUserID            = TEST_ALICE_ID,
		chainID                 = testRoomHeader().chainID,
	}
	chainKey := testChainKey0()
	buffer: [SEALED_ENVELOPE_V1_MAX_BYTES]u8
	n, err := sealSenderKeyDistribution(
		aadFields,
		0,
		chainKey,
		recipients[:],
		alice.privateKey,
		buffer[:],
	)
	assert(err == .None, fmt.tprintf("expected the distribution to seal, got %v", err))
	for name, index in names {
		distribution, openErr := openSenderKeyDistribution(
			buffer[:n],
			aadFields,
			alice.publicKey,
			ids[index],
			testEncryptionKeyPair(name),
			ownKEMKey = &testKEMKey(name).decapsulation,
		)
		assert(openErr == .None, fmt.tprintf("%s: %v", name, openErr))
		assert(distribution.chainKey == chainKey && distribution.startIndex == 0, "chain key")
		assert(distribution.epoch == 4 && distribution.roomID == TEST_ROOM_ID, "room and epoch")
	}
	_, err = openSenderKeyDistribution(
		buffer[:n],
		aadFields,
		alice.publicKey,
		TEST_DAVE_ID,
		testEncryptionKeyPair("dave"),
		ownKEMKey = &testKEMKey("dave").decapsulation,
	)
	assert(err == .NoWrapForRecipient, fmt.tprintf("expected no wrap for dave, got %v", err))

	// Each AAD field: room, epoch, sender, chain, server.
	changes: [5]RoomKeyAADFields
	for &change in changes {
		change = aadFields
	}
	changes[0].roomID += 1
	changes[1].epoch += 1
	changes[2].senderUserID = TEST_BOB_ID
	changes[3].chainID[2] ~= 0x01
	changes[4].serverIdentityPublicKey = alice.publicKey
	for change, index in changes {
		_, changeErr := openSenderKeyDistribution(
			buffer[:n],
			change,
			alice.publicKey,
			TEST_BOB_ID,
			testEncryptionKeyPair("bob"),
			ownKEMKey = &testKEMKey("bob").decapsulation,
		)
		assert(changeErr == .BadSignature, fmt.tprintf("AAD change %d: %v", index, changeErr))
	}

	// A distribution whose plaintext names another epoch than its AAD.
	plaintext: [SENDER_KEY_DISTRIBUTION_SIZE]u8
	_, err = encodeSenderKeyDistribution(
		{roomID = TEST_ROOM_ID, epoch = 5, chainID = aadFields.chainID, chainKey = chainKey},
		plaintext[:],
	)
	assert(err == .None, "expected the plaintext to encode")
	aad := makeRoomKeyAAD(aadFields)
	n, err = sealEnvelope(
		.SenderKey,
		aad[:],
		plaintext[:],
		recipients[:],
		alice.privateKey,
		buffer[:],
	)
	assert(err == .None, "expected the mismatched envelope to seal")
	_, err = openSenderKeyDistribution(
		buffer[:n],
		aadFields,
		alice.publicKey,
		TEST_BOB_ID,
		testEncryptionKeyPair("bob"),
		ownKEMKey = &testKEMKey("bob").decapsulation,
	)
	assert(err == .MismatchedKeyDistribution, fmt.tprintf("expected a mismatch, got %v", err))

	// The same AAD under the wrong envelope kind.
	n, err = sealEnvelope(
		.RoomKeyForward,
		aad[:],
		plaintext[:],
		recipients[:],
		alice.privateKey,
		buffer[:],
	)
	assert(err == .None, "expected the forward envelope to seal")
	_, err = openSenderKeyDistribution(
		buffer[:n],
		aadFields,
		alice.publicKey,
		TEST_BOB_ID,
		testEncryptionKeyPair("bob"),
		ownKEMKey = &testKEMKey("bob").decapsulation,
	)
	assert(err == .WrongKind, fmt.tprintf("expected WrongKind, got %v", err))

	// The plaintext layout's own checks.
	encoded: [SENDER_KEY_DISTRIBUTION_SIZE + 1]u8
	distribution := SenderKeyDistribution {
		roomID     = TEST_ROOM_ID,
		epoch      = 4,
		startIndex = 12,
		chainKey   = chainKey,
	}
	_, err = encodeSenderKeyDistribution(distribution, encoded[:])
	assert(err == .None, "expected the distribution to encode")
	decoded, decodeErr := decodeSenderKeyDistribution(encoded[:SENDER_KEY_DISTRIBUTION_SIZE])
	assert(decodeErr == .None && decoded == distribution, "expected a round trip")
	_, decodeErr = decodeSenderKeyDistribution(encoded[:])
	assert(decodeErr == .TrailingBytes, "expected TrailingBytes")
	_, decodeErr = decodeSenderKeyDistribution(encoded[:SENDER_KEY_DISTRIBUTION_SIZE - 1])
	assert(decodeErr == .Truncated, "expected Truncated")
	encoded[0] = 2
	_, decodeErr = decodeSenderKeyDistribution(encoded[:SENDER_KEY_DISTRIBUTION_SIZE])
	assert(decodeErr == .UnsupportedVersion, "expected UnsupportedVersion")
	invalid := distribution
	invalid.startIndex = SENDER_CHAIN_MAX_MESSAGES
	_, err = encodeSenderKeyDistribution(invalid, encoded[:])
	assert(err == .BadIndex, "expected BadIndex")
	invalid = distribution
	invalid.epoch = 0
	_, err = encodeSenderKeyDistribution(invalid, encoded[:])
	assert(err == .BadEpoch, "expected BadEpoch")
	invalid = distribution
	invalid.roomID = -1
	_, err = encodeSenderKeyDistribution(invalid, encoded[:])
	assert(err == .BadRoomID, "expected BadRoomID")
}

@(private = "file")
testForwardFields :: proc() -> RoomKeyForwardAADFields {
	return RoomKeyForwardAADFields {
		serverIdentityPublicKey = testServerPublicKey(),
		roomID = TEST_ROOM_ID,
		epoch = 3,
		senderUserID = TEST_ALICE_ID,
		chainID = testRoomHeader().chainID,
		forwarderUserID = TEST_BOB_ID,
		recipientUserID = TEST_CAROL_ID,
	}
}

// The KAT_ROOM_KEY_FORWARD envelope, sealed with the vector's fixed randomness.
@(private = "file")
testSealVectorForward :: proc(dst: []u8) -> []u8 {
	bob := testUser("bob", TEST_BOB_ID)
	fields := testForwardFields()
	plaintext: [SENDER_KEY_DISTRIBUTION_SIZE]u8
	_, encodeErr := encodeSenderKeyDistribution(
		{
			roomID = fields.roomID,
			epoch = fields.epoch,
			chainID = fields.chainID,
			chainKey = testChainKey0(),
		},
		plaintext[:],
	)
	assert(encodeErr == .None, "expected the forward plaintext to encode")
	aad := makeRoomKeyForwardAAD(fields)
	recipients := [1]EnvelopeRecipient {
		{TEST_CAROL_ID, testEncryptionKeyPair("carol").publicKey, nil},
	}
	nonceLabel := testLabel("haychat-e2ee-test-forward-nonce")
	nonce: E2EENonce
	copy(nonce[:], nonceLabel[:E2EE_NONCE_SIZE])
	n, err := sealEnvelopeWithRandomness(
		.RoomKeyForward,
		aad[:],
		plaintext[:],
		recipients[:],
		bob.privateKey,
		MessageKey(testLabel("haychat-e2ee-test-forward-message-key")),
		EncryptionPrivateKeyBytes(testLabel("haychat-e2ee-test-forward-ephemeral")),
		nonce,
		dst,
	)
	assert(err == .None, fmt.tprintf("expected the vector forward to seal, got %v", err))
	return dst[:n]
}

@(test)
testRoomKeyForwardVectorAndRoundTrip :: proc(t: ^testing.T) {
	_ = t
	bob := testUser("bob", TEST_BOB_ID)
	carolKeys := testEncryptionKeyPair("carol")
	fields := testForwardFields()
	buffer: [SEALED_ENVELOPE_V1_MAX_BYTES]u8
	vector := testSealVectorForward(buffer[:])
	assert(testHexEqual(vector, KAT_ROOM_KEY_FORWARD), "expected the forward vector bytes")
	kat: [SEALED_ENVELOPE_V1_MAX_BYTES]u8
	katBytes := testHex(KAT_ROOM_KEY_FORWARD, kat[:])
	distribution, err := openRoomKeyForward(katBytes, fields, bob.publicKey, carolKeys)
	assert(err == .None, fmt.tprintf("expected carol to open the vector forward, got %v", err))
	assert(distribution.chainKey == testChainKey0(), "expected the forwarded chain key")
	assert(distribution.startIndex == 0 && distribution.epoch == 3, "expected index and epoch")
	decoded, decodeErr := decodeSealedEnvelope(katBytes)
	assert(decodeErr == .None && decoded.kind == .RoomKeyForward, "expected a forward kind")
	assert(
		verifyRoomKeyForwardEnvelope(decoded, fields, bob.publicKey) == .None,
		"expected the server's check to accept the forward",
	)

	// A fresh forward from a later start, through the public sealing procedure.
	chainKey := advanceSenderChainKey(testChainKey0())
	carolKEM := testKEMKey("carol")
	toCarol := [1]EnvelopeRecipient{{TEST_CAROL_ID, carolKeys.publicKey, &carolKEM.encapsulation}}
	n, sealErr := sealRoomKeyForward(
		fields,
		1,
		chainKey,
		toCarol[:],
		bob.privateKey,
		buffer[:],
	)
	assert(sealErr == .None, fmt.tprintf("expected the forward to seal, got %v", sealErr))
	assert(buffer[0] == SEALED_ENVELOPE_V3_VERSION, "expected a version 3 forward")
	distribution, err = openRoomKeyForward(
		buffer[:n],
		fields,
		bob.publicKey,
		carolKeys,
		ownKEMKey = &carolKEM.decapsulation,
	)
	assert(err == .None && distribution.startIndex == 1, "expected the start index to travel")
	assert(distribution.chainKey == chainKey, "expected the chain key at index 1")

	// Nobody but the recipient opens it, even with the right AAD for themselves.
	daveFields := fields
	daveFields.recipientUserID = TEST_DAVE_ID
	daveKeys := testEncryptionKeyPair("dave")
	daveKEM := &testKEMKey("dave").decapsulation
	_, err = openRoomKeyForward(buffer[:n], daveFields, bob.publicKey, daveKeys, {}, daveKEM)
	assert(err == .BadSignature, fmt.tprintf("expected dave's AAD to fail, got %v", err))
	_, err = openRoomKeyForward(buffer[:n], fields, bob.publicKey, daveKeys, {}, daveKEM)
	assert(
		err == .UnknownWrapKey,
		fmt.tprintf("expected dave's key not to be the wrap's, got %v", err),
	)

	// The field rules: a forwarder is never the sender, nor the recipient.
	bad := fields
	bad.forwarderUserID = TEST_ALICE_ID
	_, sealErr = sealRoomKeyForward(bad, 0, chainKey, toCarol[:], bob.privateKey, buffer[:])
	assert(sealErr == .BadForwarderUserID, fmt.tprintf("sender as forwarder: %v", sealErr))
	bad = fields
	bad.forwarderUserID = 0
	_, sealErr = sealRoomKeyForward(bad, 0, chainKey, toCarol[:], bob.privateKey, buffer[:])
	assert(sealErr == .BadForwarderUserID, fmt.tprintf("no forwarder: %v", sealErr))
	bad = fields
	bad.recipientUserID = TEST_DAVE_ID
	_, sealErr = sealRoomKeyForward(bad, 0, chainKey, toCarol[:], bob.privateKey, buffer[:])
	assert(sealErr == .WrongRecipients, fmt.tprintf("a wrap for somebody else: %v", sealErr))
	bad.recipientUserID = TEST_BOB_ID
	_, sealErr = sealRoomKeyForward(bad, 0, chainKey, toCarol[:], bob.privateKey, buffer[:])
	assert(sealErr == .DuplicateRecipient, fmt.tprintf("forward to self: %v", sealErr))
	// Unless it names a device (protocol 55): then it is for another one of the same account.
	bad.binding = {
		logHash = {0 = 1},
		chainDeviceKey = {0 = 2},
	}
	bobKeys := testEncryptionKeyPair("bob")
	bobKEM := testKEMKey("bob")
	toBob := [1]EnvelopeRecipient{{TEST_BOB_ID, bobKeys.publicKey, &bobKEM.encapsulation}}
	size: int
	size, sealErr = sealRoomKeyForward(bad, 0, chainKey, toBob[:], bob.privateKey, buffer[:])
	assert(sealErr == .None, fmt.tprintf("forward to another own device: %v", sealErr))
	distribution, err = openRoomKeyForward(
		buffer[:size],
		bad,
		bob.publicKey,
		bobKeys,
		ownKEMKey = &bobKEM.decapsulation,
	)
	assert(err == .None && distribution.chainKey == chainKey, "expected it to open there")
	bad = fields
	bad.epoch = 0
	_, sealErr = sealRoomKeyForward(bad, 0, chainKey, toCarol[:], bob.privateKey, buffer[:])
	assert(sealErr == .BadEpoch, fmt.tprintf("epoch 0: %v", sealErr))
	_, sealErr = sealRoomKeyForward(
		fields,
		0,
		chainKey,
		toCarol[:],
		testUser("dave", TEST_DAVE_ID).privateKey,
		buffer[:],
	)
	assert(sealErr == .None, "a forward signed by anyone seals; the opener's pin decides")

	// For two of carol's devices, each of which opens it with its own key.
	phoneKeys, phoneKEM := testEncryptionKeyPair("carol-phone"), testKEMKey("carol-phone")
	both := [2]EnvelopeRecipient {
		toCarol[0],
		{TEST_CAROL_ID, phoneKeys.publicKey, &phoneKEM.encapsulation},
	}
	n, sealErr = sealRoomKeyForward(fields, 1, chainKey, both[:], bob.privateKey, buffer[:])
	assert(sealErr == .None, fmt.tprintf("expected two wraps, got %v", sealErr))
	for device in 0 ..< 2 {
		keys, kem := carolKeys, carolKEM
		if device == 1 {
			keys, kem = phoneKeys, phoneKEM
		}
		distribution, err = openRoomKeyForward(
			buffer[:n],
			fields,
			bob.publicKey,
			keys,
			{},
			&kem.decapsulation,
		)
		assert(err == .None, "expected every device to open it")
		assert(distribution.chainKey == chainKey, "expected the chain's key")
	}
}

@(test)
testRoomKeyForwardTamperingFails :: proc(t: ^testing.T) {
	_ = t
	alice := testUser("alice", TEST_ALICE_ID)
	bob := testUser("bob", TEST_BOB_ID)
	carolKeys := testEncryptionKeyPair("carol")
	fields := testForwardFields()
	buffer: [SEALED_ENVELOPE_V1_MAX_BYTES]u8
	vector := testSealVectorForward(buffer[:])

	// Each AAD field: server, room, epoch, original sender, chain, forwarder, recipient.
	changes: [7]RoomKeyForwardAADFields
	for &change in changes {
		change = fields
	}
	changes[0].serverIdentityPublicKey = alice.publicKey
	changes[1].roomID += 1
	changes[2].epoch += 1
	changes[3].senderUserID = TEST_DAVE_ID
	changes[4].chainID[5] ~= 0x01
	changes[5].forwarderUserID = TEST_DAVE_ID
	changes[6].recipientUserID = TEST_ERIN_ID
	for change, index in changes {
		_, err := openRoomKeyForward(vector, change, bob.publicKey, carolKeys)
		assert(err == .BadSignature, fmt.tprintf("forward AAD change %d: %v", index, err))
	}

	// The wrong forwarder key: the forward is bob's, presented as dave's or checked as alice's.
	_, err := openRoomKeyForward(vector, fields, alice.publicKey, carolKeys)
	assert(err == .BadSignature, fmt.tprintf("expected another forwarder key to fail, got %v", err))
	decoded, _ := decodeSealedEnvelope(vector)
	assert(
		verifyRoomKeyForwardEnvelope(decoded, fields, alice.publicKey) == .BadSignature,
		"expected the server's check to refuse another forwarder key",
	)

	// A flipped bit anywhere in the envelope.
	for offset in 0 ..< len(vector) {
		vector[offset] ~= 0x10
		_, flipErr := openRoomKeyForward(vector, fields, bob.publicKey, carolKeys)
		assert(flipErr != .None, fmt.tprintf("expected a flipped bit at %d to fail", offset))
		vector[offset] ~= 0x10
	}

	// A forward presented as a SenderKey distribution: the kind and the AAD differ.
	roomKeyFields := RoomKeyAADFields {
		serverIdentityPublicKey = fields.serverIdentityPublicKey,
		roomID                  = fields.roomID,
		epoch                   = fields.epoch,
		senderUserID            = TEST_BOB_ID,
		chainID                 = fields.chainID,
	}
	_, err = openSenderKeyDistribution(
		vector,
		roomKeyFields,
		bob.publicKey,
		TEST_CAROL_ID,
		carolKeys,
	)
	assert(err == .BadSignature, fmt.tprintf("forward as a SenderKey: %v", err))
	// Re-signed by bob over the SenderKey AAD, the kind still gives it away.
	forwardCopy: [SEALED_ENVELOPE_V1_MAX_BYTES]u8
	copy(forwardCopy[:], vector)
	resigned := forwardCopy[:len(vector)]
	roomKeyAAD := makeRoomKeyAAD(roomKeyFields)
	testResign(resigned, ENVELOPE_SIGNATURE_DOMAIN, roomKeyAAD[:], bob.privateKey)
	_, err = openSenderKeyDistribution(
		resigned,
		roomKeyFields,
		bob.publicKey,
		TEST_CAROL_ID,
		carolKeys,
	)
	assert(err == .WrongKind, fmt.tprintf("re-signed forward as a SenderKey: %v", err))

	// And a SenderKey distribution presented as a forward, as is and re-signed.
	recipients := [1]EnvelopeRecipient{{TEST_CAROL_ID, carolKeys.publicKey, nil}}
	senderKeyFields := roomKeyFields
	senderKeyFields.senderUserID = TEST_ALICE_ID
	other: [SEALED_ENVELOPE_V1_MAX_BYTES]u8
	senderKeyPlaintext: [SENDER_KEY_DISTRIBUTION_SIZE]u8
	_, _ = encodeSenderKeyDistribution(
		{
			roomID = senderKeyFields.roomID,
			epoch = senderKeyFields.epoch,
			chainID = senderKeyFields.chainID,
			chainKey = testChainKey0(),
		},
		senderKeyPlaintext[:],
	)
	senderKeyAAD := makeRoomKeyAAD(senderKeyFields)
	n, sealErr := sealEnvelope(
		.SenderKey,
		senderKeyAAD[:],
		senderKeyPlaintext[:],
		recipients[:],
		alice.privateKey,
		other[:],
	)
	assert(sealErr == .None, "expected the distribution to seal")
	aliceForwardFields := fields
	aliceForwardFields.forwarderUserID = TEST_BOB_ID
	_, err = openRoomKeyForward(other[:n], aliceForwardFields, alice.publicKey, carolKeys)
	assert(err == .BadSignature, fmt.tprintf("SenderKey as a forward: %v", err))
	forwardAAD := makeRoomKeyForwardAAD(fields)
	testResign(other[:n], ENVELOPE_SIGNATURE_DOMAIN, forwardAAD[:], bob.privateKey)
	_, err = openRoomKeyForward(other[:n], fields, bob.publicKey, carolKeys)
	assert(err == .WrongKind, fmt.tprintf("re-signed SenderKey as a forward: %v", err))

	// Two wraps, both carol's and bob's, signed by bob: refused, a forward has one recipient.
	twoRecipients := [2]EnvelopeRecipient {
		{TEST_CAROL_ID, carolKeys.publicKey, nil},
		{TEST_BOB_ID, testEncryptionKeyPair("bob").publicKey, nil},
	}
	plaintext: [SENDER_KEY_DISTRIBUTION_SIZE]u8
	_, _ = encodeSenderKeyDistribution(
		{roomID = fields.roomID, epoch = fields.epoch, chainID = fields.chainID},
		plaintext[:],
	)
	n, sealErr = sealEnvelope(
		.RoomKeyForward,
		forwardAAD[:],
		plaintext[:],
		twoRecipients[:],
		bob.privateKey,
		other[:],
	)
	assert(sealErr == .None, "expected the two-wrap forward to seal")
	_, err = openRoomKeyForward(other[:n], fields, bob.publicKey, carolKeys)
	assert(err == .WrongRecipients, fmt.tprintf("two-wrap forward: %v", err))

	// A plaintext naming another epoch than the AAD.
	_, _ = encodeSenderKeyDistribution(
		{roomID = fields.roomID, epoch = fields.epoch + 1, chainID = fields.chainID},
		plaintext[:],
	)
	n, sealErr = sealEnvelope(
		.RoomKeyForward,
		forwardAAD[:],
		plaintext[:],
		recipients[:],
		bob.privateKey,
		other[:],
	)
	assert(sealErr == .None, "expected the mismatched forward to seal")
	_, err = openRoomKeyForward(other[:n], fields, bob.publicKey, carolKeys)
	assert(err == .MismatchedKeyDistribution, fmt.tprintf("mismatched forward: %v", err))
}

@(test)
testSafetyNumber :: proc(t: ^testing.T) {
	_ = t
	alice := testUser("alice", TEST_ALICE_ID)
	bob := testUser("bob", TEST_BOB_ID)
	carol := testUser("carol", TEST_CAROL_ID)
	aliceBob := computeSafetyNumber(alice.publicKey, bob.publicKey)
	assert(aliceBob == computeSafetyNumber(bob.publicKey, alice.publicKey), "expected symmetry")
	text := formatSafetyNumber(aliceBob)
	assert(string(text[:]) == KAT_SAFETY_NUMBER, fmt.tprintf("got %s", string(text[:])))
	assert(aliceBob != computeSafetyNumber(alice.publicKey, carol.publicKey), "expected a pair")
	for group in aliceBob {
		assert(group < 100_000, "expected five-digit groups")
	}
	small := SafetyNumber{0, 1, 12, 123, 1234, 12345, 99999, 0, 0, 0, 0, 7}
	smallText := formatSafetyNumber(small)
	assert(
		string(smallText[:]) ==
		"00000 00001 00012 00123 01234 12345 99999 00000 00000 00000 00000 00007",
		fmt.tprintf("expected zero-padded groups, got %s", string(smallText[:])),
	)
}

// ---------------------------------------------------------------------------------------------
// Member log.

// A log under construction: entries is every accepted entry's bytes (owned), state the state
// they prove. pins answers lookups for the replay context.
@(private = "file")
TestRoomLog :: struct {
	state:   RoomLogState,
	entries: [dynamic][]u8,
	pins:    map[int]IdentityPublicKeyBytes,
}

@(private = "file")
testRoomLogPinLookup :: proc(userData: rawptr, userID: int) -> (IdentityPublicKeyBytes, bool) {
	log := (^TestRoomLog)(userData)
	key, found := log.pins[userID]
	return key, found
}

@(private = "file")
testRoomLogContext :: proc(log: ^TestRoomLog) -> RoomLogContext {
	return RoomLogContext {
		serverIdentityPublicKey = testServerPublicKey(),
		lookupPin = testRoomLogPinLookup,
		pinUserData = log,
	}
}

@(private = "file")
testRoomLogMake :: proc() -> TestRoomLog {
	return TestRoomLog{state = RoomLogState_init(TEST_ROOM_ID)}
}

@(private = "file")
testRoomLogDestroy :: proc(log: ^TestRoomLog) {
	for entry in log.entries {
		delete(entry)
	}
	delete(log.entries)
	delete(log.pins)
	RoomLogState_deinit(&log.state)
}

// The next entry for log: version and prevHash from its head.
@(private = "file")
testRoomLogNext :: proc(
	log: ^TestRoomLog,
	action: RoomLogAction,
	target: TestUser,
	actor: TestUser,
) -> RoomLogEntry {
	return RoomLogEntry {
		roomID = TEST_ROOM_ID,
		version = log.state.version + 1,
		prevHash = log.state.headHash,
		action = action,
		targetUserID = target.id,
		targetIdentityKey = target.publicKey,
		actorUserID = actor.id,
		createdAt = TEST_CREATED_AT + u64(log.state.version),
	}
}

// Signs entry as signer (none for a zero signer), encodes it into a new allocation.
@(private = "file")
testRoomLogEncode :: proc(entry: RoomLogEntry, signer: TestUser) -> []u8 {
	entry := entry
	if signer.id != 0 {
		err := signRoomLogEntry(&entry, testServerPublicKey(), signer.privateKey)
		assert(err == .None, fmt.tprintf("expected the entry to sign, got %v", err))
	}
	buffer: [ROOM_LOG_ENTRY_MAX_BYTES]u8
	n, err := encodeRoomLogEntry(entry, buffer[:])
	assert(err == .None, fmt.tprintf("expected the entry to encode, got %v", err))
	return clone_bytes(buffer[:n])
}

// Applies data to log; keeps it on success, frees it otherwise. Returns the apply result.
@(private = "file")
testRoomLogApply :: proc(log: ^TestRoomLog, data: []u8) -> RoomLogError {
	_, err := RoomLogState_apply(&log.state, data, testRoomLogContext(log))
	if err != .None {
		delete(data)
		return err
	}
	append(&log.entries, data)
	return .None
}

@(private = "file")
testRoomLogTry :: proc(
	log: ^TestRoomLog,
	action: RoomLogAction,
	target: TestUser,
	actor: TestUser,
) -> RoomLogError {
	entry := testRoomLogNext(log, action, target, actor)
	if action == .SetAccess {
		entry.targetUserID = 0
		entry.targetIdentityKey = {}
		entry.settings = {
			access            = log.state.access == .AdminInvite ? .MemberInvite : .AdminInvite,
			historyVisibility = log.state.historyVisibility,
		}
	}
	return testRoomLogApply(log, testRoomLogEncode(entry, actor))
}

@(private = "file")
clone_bytes :: proc(data: []u8) -> []u8 {
	copied := make([]u8, len(data))
	copy(copied, data)
	return copied
}

// Creates the room as alice with managers alice and carol (carol not a member).
@(private = "file")
testRoomLogCreate :: proc(
	log: ^TestRoomLog,
	access: RoomLogAccess,
	creatorJoins := true,
) -> RoomLogError {
	alice := testUser("alice", TEST_ALICE_ID)
	carol := testUser("carol", TEST_CAROL_ID)
	managers := [2]RoomLogManager{{alice.id, alice.publicKey}, {carol.id, carol.publicKey}}
	entry := testRoomLogNext(log, .Create, alice, alice)
	entry.createdAt = TEST_CREATED_AT
	entry.settings = {
		access            = access,
		historyVisibility = .Full,
		creatorJoins      = creatorJoins,
		managers          = managers[:],
	}
	return testRoomLogApply(log, testRoomLogEncode(entry, alice))
}

@(test)
testRoomLogCreateVector :: proc(t: ^testing.T) {
	_ = t
	log := testRoomLogMake()
	defer testRoomLogDestroy(&log)
	err := testRoomLogCreate(&log, .AdminInvite)
	assert(err == .None, fmt.tprintf("expected the Create to apply, got %v", err))
	assert(testHexEqual(log.entries[0], KAT_ROOM_LOG_CREATE), fmt.tprintf("%x", log.entries[0]))
	hash := hashRoomLogEntry(log.entries[0])
	assert(testHexEqual(hash[:], KAT_ROOM_LOG_CREATE_HASH), "expected the vector hash")
	assert(log.state.headHash == hash && log.state.version == 1, "expected the head")
	assert(log.state.access == .AdminInvite && log.state.historyVisibility == .Full, "settings")
	assert(len(log.state.members) == 1 && RoomLogState_isMember(log.state, TEST_ALICE_ID), "alice")
	assert(RoomLogState_isManager(log.state, TEST_CAROL_ID), "expected carol as a manager")
	assert(!RoomLogState_isMember(log.state, TEST_CAROL_ID), "expected carol not a member")
	assert(len(log.state.identities) == 2, "expected two named identities")

	// The Python bytes decode to the same fields and replay to the same state.
	vectorBuffer: [ROOM_LOG_ENTRY_MAX_BYTES]u8
	vector := testHex(KAT_ROOM_LOG_CREATE, vectorBuffer[:])
	managers: [ROOM_LOG_MANAGERS_MAX]RoomLogManager
	entry, decodeErr := decodeRoomLogEntry(vector, managers[:])
	assert(decodeErr == .None, fmt.tprintf("expected the vector to decode, got %v", decodeErr))
	assert(entry.action == .Create && len(entry.settings.managers) == 2, "expected the Create")
	assert(entry.settings.creatorJoins, "expected creatorJoins")
	entries := [1][]u8{vector}
	state, replayErr, _ := replayRoomLog(TEST_ROOM_ID, entries[:], testRoomLogContext(&log))
	defer RoomLogState_deinit(&state)
	assert(replayErr == .None && state.headHash == hash, "expected the vector to replay")

	// Every flipped byte is refused.
	for index in 0 ..< len(vector) {
		vector[index] ~= 0x01
		fresh := RoomLogState_init(TEST_ROOM_ID)
		_, tamperErr := RoomLogState_apply(&fresh, vector, testRoomLogContext(&log))
		RoomLogState_deinit(&fresh)
		vector[index] ~= 0x01
		assert(tamperErr != .None, fmt.tprintf("byte %d applied", index))
	}
}

@(test)
testRoomLogValidChainAndReplay :: proc(t: ^testing.T) {
	_ = t
	alice := testUser("alice", TEST_ALICE_ID)
	bob := testUser("bob", TEST_BOB_ID)
	carol := testUser("carol", TEST_CAROL_ID)
	dave := testUser("dave", TEST_DAVE_ID)
	erin := testUser("erin", TEST_ERIN_ID)
	server := TestUser{}
	log := testRoomLogMake()
	defer testRoomLogDestroy(&log)

	steps := [?]struct {
		action: RoomLogAction,
		target: TestUser,
		actor:  TestUser,
	} {
		{.Add, bob, alice}, // a manager who is a member adds
		{.Add, dave, carol}, // a manager who is not a member adds
		{.Remove, bob, server}, // the server removes on its own
		{.Leave, dave, dave},
		{.AddManager, erin, alice},
		{.RemoveManager, carol, erin}, // a new manager removes an old one
		{.SetAccess, {}, alice}, // to Member invite
		{.Add, erin, alice}, // a manager adds themselves
		{.Add, bob, erin}, // a member invites in a Member invite room
		{.Remove, erin, alice}, // a manager removes a member (even a manager)
	}
	assert(testRoomLogCreate(&log, .AdminInvite) == .None, "expected the Create")
	for step, index in steps {
		err := testRoomLogTry(&log, step.action, step.target, step.actor)
		assert(err == .None, fmt.tprintf("step %d (%v): %v", index, step.action, err))
	}
	state := &log.state
	assert(state.version == len(steps) + 1, "expected one version per entry")
	assert(state.access == .MemberInvite, "expected Member invite after SetAccess")
	assert(len(state.members) == 2, fmt.tprintf("members: %v", state.members))
	assert(RoomLogState_isMember(state^, TEST_ALICE_ID), "expected alice")
	assert(RoomLogState_isMember(state^, TEST_BOB_ID), "expected bob")
	assert(len(state.managers) == 2, fmt.tprintf("managers: %v", state.managers))
	assert(RoomLogState_isManager(state^, TEST_ERIN_ID), "expected erin as manager")
	assert(!RoomLogState_isManager(state^, TEST_CAROL_ID), "expected carol removed")
	assert(len(state.identities) == 5, "expected every named user")

	// The whole log replays to the same head, with or without a known head on the way.
	ctx := testRoomLogContext(&log)
	head := RoomLogState_head(state^)
	replayed, err, _ := replayRoomLog(TEST_ROOM_ID, log.entries[:], ctx)
	defer RoomLogState_deinit(&replayed)
	assert(err == .None && RoomLogState_head(replayed) == head, "expected the same head")
	assert(len(replayed.members) == 2 && len(replayed.managers) == 2, "expected the same state")
	middle := RoomLogHead {
		version = 4,
		hash    = hashRoomLogEntry(log.entries[3]),
	}
	again, againErr, _ := replayRoomLog(TEST_ROOM_ID, log.entries[:], ctx, middle)
	defer RoomLogState_deinit(&again)
	assert(againErr == .None, fmt.tprintf("expected a known head to pass, got %v", againErr))

	// Validate checks without applying.
	next := testRoomLogEncode(testRoomLogNext(&log, .Add, carol, alice), alice)
	defer delete(next)
	_, validateErr := RoomLogState_validate(&log.state, next, ctx)
	assert(validateErr == .None && log.state.version == head.version, "expected no change")
	// A duplicate of the head is refused (the caller compares hashes to tell it from a fork).
	_, duplicateErr := RoomLogState_apply(&log.state, log.entries[len(log.entries) - 1], ctx)
	assert(duplicateErr == .VersionNotNext, "expected a duplicate to be refused")
}

@(test)
testRoomLogAuthorization :: proc(t: ^testing.T) {
	_ = t
	alice := testUser("alice", TEST_ALICE_ID)
	bob := testUser("bob", TEST_BOB_ID)
	carol := testUser("carol", TEST_CAROL_ID)
	dave := testUser("dave", TEST_DAVE_ID)
	erin := testUser("erin", TEST_ERIN_ID)

	{
		// Admin invite: only managers add.
		log := testRoomLogMake()
		defer testRoomLogDestroy(&log)
		assert(testRoomLogCreate(&log, .AdminInvite) == .None, "expected the Create")
		assert(testRoomLogTry(&log, .Add, bob, alice) == .None, "expected alice to add bob")
		err := testRoomLogTry(&log, .Add, dave, bob)
		assert(err == .NotAuthorized, fmt.tprintf("member add in Admin invite: %v", err))
		err = testRoomLogTry(&log, .Add, dave, dave)
		assert(err == .NotAuthorized, fmt.tprintf("outsider add: %v", err))
		err = testRoomLogTry(&log, .Add, bob, alice)
		assert(err == .AlreadyMember, fmt.tprintf("double add: %v", err))
		err = testRoomLogTry(&log, .SetAccess, {}, bob)
		assert(err == .NotAuthorized, fmt.tprintf("SetAccess by a member: %v", err))
		err = testRoomLogTry(&log, .AddManager, bob, bob)
		assert(err == .NotAuthorized, fmt.tprintf("AddManager by a member: %v", err))
		err = testRoomLogTry(&log, .AddManager, carol, alice)
		assert(err == .AlreadyManager, fmt.tprintf("AddManager of a manager: %v", err))
		err = testRoomLogTry(&log, .RemoveManager, alice, bob)
		assert(err == .NotAuthorized, fmt.tprintf("RemoveManager by a member: %v", err))
		err = testRoomLogTry(&log, .RemoveManager, bob, alice)
		assert(err == .NotManager, fmt.tprintf("RemoveManager of a member: %v", err))
		err = testRoomLogTry(&log, .Remove, alice, bob)
		assert(err == .NotAuthorized, fmt.tprintf("Remove by a member: %v", err))
		err = testRoomLogTry(&log, .Remove, dave, alice)
		assert(err == .NotMember, fmt.tprintf("Remove of a non-member: %v", err))
		err = testRoomLogTry(&log, .Leave, bob, alice)
		assert(err == .LeaveNotSelf, fmt.tprintf("Leave signed by another: %v", err))
		err = testRoomLogTry(&log, .Leave, dave, dave)
		assert(err == .NotMember, fmt.tprintf("Leave of a non-member: %v", err))
		// Managers who are not members do count as signers.
		assert(testRoomLogTry(&log, .Add, erin, carol) == .None, "expected carol to add erin")
		assert(testRoomLogTry(&log, .Remove, erin, carol) == .None, "and to remove her")
	}
	{
		// Member invite: members add too, but still do not remove.
		log := testRoomLogMake()
		defer testRoomLogDestroy(&log)
		assert(testRoomLogCreate(&log, .MemberInvite) == .None, "expected the Create")
		assert(testRoomLogTry(&log, .Add, bob, alice) == .None, "expected alice to add bob")
		assert(testRoomLogTry(&log, .Add, dave, bob) == .None, "expected bob to invite dave")
		err := testRoomLogTry(&log, .Add, erin, erin)
		assert(err == .NotAuthorized, fmt.tprintf("outsider add: %v", err))
		err = testRoomLogTry(&log, .Remove, dave, bob)
		assert(err == .NotAuthorized, fmt.tprintf("member removal: %v", err))
		err = testRoomLogTry(&log, .SetAccess, {}, bob)
		assert(err == .NotAuthorized, fmt.tprintf("SetAccess by a member: %v", err))
		assert(testRoomLogTry(&log, .Leave, dave, dave) == .None, "expected dave to leave")
	}
}

@(test)
testRoomLogSignaturesAndUnsignedEntries :: proc(t: ^testing.T) {
	_ = t
	alice := testUser("alice", TEST_ALICE_ID)
	bob := testUser("bob", TEST_BOB_ID)
	dave := testUser("dave", TEST_DAVE_ID)
	server := TestUser{}
	log := testRoomLogMake()
	defer testRoomLogDestroy(&log)
	assert(testRoomLogCreate(&log, .AdminInvite) == .None, "expected the Create")
	assert(testRoomLogTry(&log, .Add, bob, alice) == .None, "expected alice to add bob")

	// An unsigned Add (the server adding a reader) is refused.
	unsignedAdd := testRoomLogNext(&log, .Add, dave, server)
	err := testRoomLogApply(&log, testRoomLogEncode(unsignedAdd, server))
	assert(err == .Unsigned, fmt.tprintf("expected an unsigned Add refused, got %v", err))
	// An unsigned Remove with leftovers of a signature is malformed.
	malformed := testRoomLogNext(&log, .Remove, bob, server)
	malformed.signature[0] = 1
	err = testRoomLogApply(&log, testRoomLogEncode(malformed, server))
	assert(err == .MalformedUnsigned, fmt.tprintf("expected MalformedUnsigned, got %v", err))
	malformed.signature = {}
	malformed.actorIdentityKey = alice.publicKey
	err = testRoomLogApply(&log, testRoomLogEncode(malformed, server))
	assert(err == .MalformedUnsigned, fmt.tprintf("expected MalformedUnsigned, got %v", err))

	// An Add signed by bob's key but claiming alice as the actor.
	forged := testRoomLogNext(&log, .Add, dave, alice)
	forgedBytes := testRoomLogEncode(forged, bob)
	endian.unchecked_put_u64le(forgedBytes[90:98], u64(TEST_ALICE_ID))
	err = testRoomLogApply(&log, forgedBytes)
	assert(err == .IdentityKeyMismatch, fmt.tprintf("expected the actor's key, got %v", err))
	// A signature over another server's key.
	otherServer := testRoomLogNext(&log, .Add, dave, alice)
	signErr := signRoomLogEntry(&otherServer, bob.publicKey, alice.privateKey)
	assert(signErr == .None, "expected the entry to sign")
	err = testRoomLogApply(&log, testRoomLogEncode(otherServer, server))
	assert(err == .BadSignature, fmt.tprintf("expected another server refused, got %v", err))
	// A broken signature byte.
	broken := testRoomLogEncode(testRoomLogNext(&log, .Add, dave, alice), alice)
	broken[len(broken) - 1] ~= 0x01
	err = testRoomLogApply(&log, broken)
	assert(err == .BadSignature, fmt.tprintf("expected BadSignature, got %v", err))

	// The unsigned removal is accepted.
	err = testRoomLogTry(&log, .Remove, bob, server)
	assert(err == .None, fmt.tprintf("expected the server's removal, got %v", err))
	assert(!RoomLogState_isMember(log.state, TEST_BOB_ID), "expected bob removed")
	err = testRoomLogTry(&log, .Leave, bob, server)
	assert(err == .Unsigned, fmt.tprintf("expected an unsigned Leave refused, got %v", err))
}

// Protocol 33 (#195): the server's unsigned RemoveManager, which a ban writes after its Remove.
@(test)
testRoomLogServerRemoveManager :: proc(t: ^testing.T) {
	_ = t
	alice := testUser("alice", TEST_ALICE_ID)
	bob := testUser("bob", TEST_BOB_ID)
	carol := testUser("carol", TEST_CAROL_ID)
	dave := testUser("dave", TEST_DAVE_ID)
	server := TestUser{}
	log := testRoomLogMake()
	defer testRoomLogDestroy(&log)
	// alice member and manager, carol a manager only, bob a member.
	assert(testRoomLogCreate(&log, .AdminInvite) == .None, "expected the Create")
	assert(testRoomLogTry(&log, .Add, bob, alice) == .None, "expected alice to add bob")

	// Never of a member: the server removes the member first.
	err := testRoomLogTry(&log, .RemoveManager, alice, server)
	assert(err == .ManagerStillMember, fmt.tprintf("expected ManagerStillMember, got %v", err))
	// A server entry carries no actor key and no signature.
	malformed := testRoomLogNext(&log, .RemoveManager, carol, server)
	malformed.signature[0] = 1
	err = testRoomLogApply(&log, testRoomLogEncode(malformed, server))
	assert(err == .MalformedUnsigned, fmt.tprintf("expected MalformedUnsigned, got %v", err))
	malformed.signature = {}
	malformed.actorIdentityKey = alice.publicKey
	err = testRoomLogApply(&log, testRoomLogEncode(malformed, server))
	assert(err == .MalformedUnsigned, fmt.tprintf("expected MalformedUnsigned, got %v", err))
	// An unsigned entry that names an actor is not the server's: it needs that actor's
	// signature.
	claimed := testRoomLogNext(&log, .RemoveManager, carol, alice)
	claimed.actorIdentityKey = alice.publicKey
	err = testRoomLogApply(&log, testRoomLogEncode(claimed, server))
	assert(err == .BadSignature, fmt.tprintf("expected an unsigned actor refused, got %v", err))
	// The other manager changes stay signed.
	err = testRoomLogTry(&log, .AddManager, dave, server)
	assert(err == .Unsigned, fmt.tprintf("expected an unsigned AddManager refused, got %v", err))

	// A manager who is not a member goes at once.
	err = testRoomLogTry(&log, .RemoveManager, carol, server)
	assert(err == .None, fmt.tprintf("expected the server to remove carol, got %v", err))
	assert(!RoomLogState_isManager(log.state, TEST_CAROL_ID), "expected carol no manager")
	err = testRoomLogTry(&log, .RemoveManager, carol, server)
	assert(err == .NotManager, fmt.tprintf("expected NotManager, got %v", err))

	// A signed removal of the last manager is still refused while the room has members.
	err = testRoomLogTry(&log, .RemoveManager, alice, alice)
	assert(err == .LastManager, fmt.tprintf("expected LastManager, got %v", err))
	// The server's is not: a ban's Remove, then its RemoveManager, leaves no manager.
	assert(testRoomLogTry(&log, .Remove, alice, server) == .None, "expected alice removed")
	err = testRoomLogTry(&log, .RemoveManager, alice, server)
	assert(err == .None, fmt.tprintf("expected the last manager removed, got %v", err))
	assert(len(log.state.managers) == 0, "expected no manager left")
	assert(RoomLogState_isMember(log.state, TEST_BOB_ID), "expected bob still a member")

	// Without a manager nobody adds to an Admin invite room or changes its managers or access.
	err = testRoomLogTry(&log, .Add, dave, bob)
	assert(err == .NotAuthorized, fmt.tprintf("expected a member's Add refused, got %v", err))
	err = testRoomLogTry(&log, .AddManager, bob, bob)
	assert(err == .NotAuthorized, fmt.tprintf("expected AddManager refused, got %v", err))
	err = testRoomLogTry(&log, .SetAccess, {}, bob)
	assert(err == .NotAuthorized, fmt.tprintf("expected SetAccess refused, got %v", err))
	err = testRoomLogTry(&log, .Add, alice, alice)
	assert(err == .NotAuthorized, fmt.tprintf("expected the old manager refused, got %v", err))

	// The whole log replays, and the server still removes members.
	ctx := testRoomLogContext(&log)
	replayed, replayErr, _ := replayRoomLog(TEST_ROOM_ID, log.entries[:], ctx)
	assert(replayErr == .None, fmt.tprintf("expected the log to replay, got %v", replayErr))
	assert(len(replayed.managers) == 0 && len(replayed.members) == 1, "expected bob alone")
	RoomLogState_deinit(&replayed)
	assert(testRoomLogTry(&log, .Remove, bob, server) == .None, "expected bob removed")
	assert(len(log.state.members) == 0, "expected an empty room")
}

@(test)
testRoomLogChainingForksAndRollback :: proc(t: ^testing.T) {
	_ = t
	alice := testUser("alice", TEST_ALICE_ID)
	bob := testUser("bob", TEST_BOB_ID)
	dave := testUser("dave", TEST_DAVE_ID)
	log := testRoomLogMake()
	defer testRoomLogDestroy(&log)
	assert(testRoomLogCreate(&log, .AdminInvite) == .None, "expected the Create")
	assert(testRoomLogTry(&log, .Add, bob, alice) == .None, "expected bob added")
	assert(testRoomLogTry(&log, .Add, dave, alice) == .None, "expected dave added")
	ctx := testRoomLogContext(&log)

	brokenHash := testRoomLogNext(&log, .Remove, dave, alice)
	brokenHash.prevHash[0] ~= 0x01
	err := testRoomLogApply(&log, testRoomLogEncode(brokenHash, alice))
	assert(err == .BadPrevHash, fmt.tprintf("expected BadPrevHash, got %v", err))
	skipped := testRoomLogNext(&log, .Remove, dave, alice)
	skipped.version += 1
	err = testRoomLogApply(&log, testRoomLogEncode(skipped, alice))
	assert(err == .VersionNotNext, fmt.tprintf("expected VersionNotNext, got %v", err))
	otherRoom := testRoomLogNext(&log, .Remove, dave, alice)
	otherRoom.roomID += 1
	err = testRoomLogApply(&log, testRoomLogEncode(otherRoom, alice))
	assert(err == .WrongRoom, fmt.tprintf("expected WrongRoom, got %v", err))
	secondCreate := testRoomLogNext(&log, .Create, alice, alice)
	managers := [1]RoomLogManager{{alice.id, alice.publicKey}}
	secondCreate.settings = {
		access            = .AdminInvite,
		historyVisibility = .Full,
		managers          = managers[:],
	}
	err = testRoomLogApply(&log, testRoomLogEncode(secondCreate, alice))
	assert(err == .UnexpectedCreate, fmt.tprintf("expected UnexpectedCreate, got %v", err))

	// A log rewritten on the server: the entry at the verified head's version changes.
	head := RoomLogState_head(log.state)
	rewritten: TestRoomLog = testRoomLogMake()
	defer testRoomLogDestroy(&rewritten)
	assert(testRoomLogCreate(&rewritten, .AdminInvite) == .None, "expected the Create")
	assert(testRoomLogTry(&rewritten, .Add, bob, alice) == .None, "expected bob added")
	carol := testUser("carol", TEST_CAROL_ID)
	assert(testRoomLogTry(&rewritten, .Add, dave, carol) == .None, "a different version 3")
	_, forkErr, forkIndex := replayRoomLog(TEST_ROOM_ID, rewritten.entries[:], ctx, head)
	assert(forkErr == .Fork && forkIndex == 2, fmt.tprintf("expected Fork, got %v", forkErr))
	// The rewritten log is valid on its own; only the known head catches it.
	fresh, freshErr, _ := replayRoomLog(TEST_ROOM_ID, rewritten.entries[:], ctx)
	defer RoomLogState_deinit(&fresh)
	assert(freshErr == .None, "expected the rewritten log to be valid without a head")
	// A log that stops before the verified head.
	_, rollbackErr, rollbackIndex := replayRoomLog(TEST_ROOM_ID, log.entries[:2], ctx, head)
	assert(rollbackErr == .Rollback && rollbackIndex == 2, "expected Rollback")
	// Entries out of order, and an empty log.
	swapped := [3][]u8{log.entries[0], log.entries[2], log.entries[1]}
	_, swapErr, swapIndex := replayRoomLog(TEST_ROOM_ID, swapped[:], ctx)
	assert(swapErr == .VersionNotNext && swapIndex == 1, "expected out-of-order refused")
	_, emptyErr, _ := replayRoomLog(TEST_ROOM_ID, nil, ctx)
	assert(emptyErr == .EmptyLog, "expected an empty log refused")
	firstNotCreate := [1][]u8{log.entries[1]}
	_, firstErr, _ := replayRoomLog(TEST_ROOM_ID, firstNotCreate[:], ctx)
	assert(firstErr == .BadPrevHash || firstErr == .VersionNotNext, "expected a version 1")
}

@(test)
testRoomLogCreateRulesAndManagers :: proc(t: ^testing.T) {
	_ = t
	alice := testUser("alice", TEST_ALICE_ID)
	bob := testUser("bob", TEST_BOB_ID)
	carol := testUser("carol", TEST_CAROL_ID)
	server := TestUser{}

	{
		// The first entry must be a Create.
		log := testRoomLogMake()
		defer testRoomLogDestroy(&log)
		err := testRoomLogTry(&log, .Add, bob, alice)
		assert(err == .FirstEntryNotCreate, fmt.tprintf("expected a Create first, got %v", err))
		err = testRoomLogTry(&log, .Remove, bob, server)
		assert(err == .FirstEntryNotCreate, "expected an unsigned first entry refused")

		create := testRoomLogNext(&log, .Create, alice, alice)
		withoutCreator := [1]RoomLogManager{{carol.id, carol.publicKey}}
		create.settings = {
			access            = .AdminInvite,
			historyVisibility = .FromJoin,
			managers          = withoutCreator[:],
		}
		err = testRoomLogApply(&log, testRoomLogEncode(create, alice))
		assert(err == .CreatorNotManager, fmt.tprintf("expected CreatorNotManager, got %v", err))
		withCreator := [1]RoomLogManager{{alice.id, alice.publicKey}}
		create.settings.managers = withCreator[:]
		create.targetUserID = bob.id
		create.targetIdentityKey = bob.publicKey
		err = testRoomLogApply(&log, testRoomLogEncode(create, alice))
		assert(err == .CreatorNotTarget, fmt.tprintf("expected CreatorNotTarget, got %v", err))
		// The creator's manager entry naming another key than the creator's.
		create.targetUserID = alice.id
		create.targetIdentityKey = alice.publicKey
		wrongKey := [1]RoomLogManager{{alice.id, bob.publicKey}}
		create.settings.managers = wrongKey[:]
		err = testRoomLogApply(&log, testRoomLogEncode(create, alice))
		assert(err == .IdentityKeyMismatch, fmt.tprintf("expected a key mismatch, got %v", err))

		// creatorJoins false: the creator manages a room it is not in.
		create.settings.managers = withCreator[:]
		err = testRoomLogApply(&log, testRoomLogEncode(create, alice))
		assert(err == .None, fmt.tprintf("expected the Create, got %v", err))
		assert(len(log.state.members) == 0, "expected no members without creatorJoins")
		assert(testRoomLogTry(&log, .Add, bob, alice) == .None, "expected a non-member to add")
	}
	{
		// The last manager cannot leave the role while the room has members.
		log := testRoomLogMake()
		defer testRoomLogDestroy(&log)
		assert(testRoomLogCreate(&log, .AdminInvite) == .None, "expected the Create")
		assert(testRoomLogTry(&log, .RemoveManager, carol, alice) == .None, "expected carol out")
		err := testRoomLogTry(&log, .RemoveManager, alice, alice)
		assert(err == .LastManager, fmt.tprintf("expected LastManager, got %v", err))
		assert(testRoomLogTry(&log, .Leave, alice, alice) == .None, "expected alice to leave")
		err = testRoomLogTry(&log, .RemoveManager, alice, alice)
		assert(err == .None, fmt.tprintf("expected an empty room's last manager out, got %v", err))
		err = testRoomLogTry(&log, .Add, bob, alice)
		assert(err == .NotAuthorized, "expected nobody to add after that")
	}
	{
		// SetAccess keeps the history visibility.
		log := testRoomLogMake()
		defer testRoomLogDestroy(&log)
		assert(testRoomLogCreate(&log, .AdminInvite) == .None, "expected the Create")
		entry := testRoomLogNext(&log, .SetAccess, {}, alice)
		entry.settings = {
			access            = .MemberInvite,
			historyVisibility = .FromJoin,
		}
		err := testRoomLogApply(&log, testRoomLogEncode(entry, alice))
		assert(err == .HistoryVisibilityChanged, fmt.tprintf("expected a refusal, got %v", err))
		assert(testRoomLogTry(&log, .SetAccess, {}, carol) == .None, "expected carol to switch")
		assert(log.state.access == .MemberInvite, "expected Member invite")
	}
}

@(test)
testRoomLogPinsAndIdentityKeys :: proc(t: ^testing.T) {
	_ = t
	alice := testUser("alice", TEST_ALICE_ID)
	bob := testUser("bob", TEST_BOB_ID)
	impostor := testUser("impostor", TEST_BOB_ID)
	log := testRoomLogMake()
	defer testRoomLogDestroy(&log)
	assert(testRoomLogCreate(&log, .AdminInvite) == .None, "expected the Create")

	// A pin that disagrees with the log's key for bob.
	log.pins[TEST_BOB_ID] = impostor.publicKey
	err := testRoomLogTry(&log, .Add, bob, alice)
	assert(err == .PinMismatch, fmt.tprintf("expected PinMismatch, got %v", err))
	log.pins[TEST_BOB_ID] = bob.publicKey
	assert(testRoomLogTry(&log, .Add, bob, alice) == .None, "expected the pinned key accepted")
	assert(testRoomLogTry(&log, .Remove, bob, alice) == .None, "expected bob removed")

	// Without a pin, the log still holds bob to the key it named first.
	delete_key(&log.pins, TEST_BOB_ID)
	err = testRoomLogTry(&log, .Add, impostor, alice)
	assert(err == .IdentityKeyMismatch, fmt.tprintf("expected a key mismatch, got %v", err))
	// The actor's pin is checked too.
	log.pins[TEST_ALICE_ID] = impostor.publicKey
	err = testRoomLogTry(&log, .Add, bob, alice)
	assert(err == .PinMismatch, fmt.tprintf("expected the actor's pin checked, got %v", err))
	delete_key(&log.pins, TEST_ALICE_ID)

	// No lookup at all: every key is a first use.
	ctx := testRoomLogContext(&log)
	ctx.lookupPin = nil
	state, replayErr, _ := replayRoomLog(TEST_ROOM_ID, log.entries[:], ctx)
	defer RoomLogState_deinit(&state)
	assert(replayErr == .None, "expected a replay without pins")
	assert(state.identities[TEST_BOB_ID] == bob.publicKey, "expected bob's key to be reported")
}

@(test)
testRoomLogRoomFull :: proc(t: ^testing.T) {
	_ = t
	alice := testUser("alice", TEST_ALICE_ID)
	log := testRoomLogMake()
	defer testRoomLogDestroy(&log)
	assert(testRoomLogCreate(&log, .AdminInvite) == .None, "expected the Create")
	for index in 1 ..< ENCRYPTED_ROOM_MEMBERS_MAX {
		member := testUser(fmt.tprintf("member-%d", index), 1000 + index)
		err := testRoomLogTry(&log, .Add, member, alice)
		assert(err == .None, fmt.tprintf("member %d: %v", index, err))
	}
	assert(len(log.state.members) == ENCRYPTED_ROOM_MEMBERS_MAX, "expected a full room")
	extra := testUser("member-extra", 5000)
	err := testRoomLogTry(&log, .Add, extra, alice)
	assert(err == .RoomFull, fmt.tprintf("expected RoomFull, got %v", err))
}

@(test)
testRoomLogEncodingRules :: proc(t: ^testing.T) {
	_ = t
	alice := testUser("alice", TEST_ALICE_ID)
	bob := testUser("bob", TEST_BOB_ID)
	buffer: [ROOM_LOG_ENTRY_MAX_BYTES + 1]u8
	managerBuffer: [ROOM_LOG_MANAGERS_MAX]RoomLogManager

	add := RoomLogEntry {
		roomID            = TEST_ROOM_ID,
		version           = 2,
		action            = .Add,
		targetUserID      = bob.id,
		targetIdentityKey = bob.publicKey,
		actorUserID       = alice.id,
	}
	assert(signRoomLogEntry(&add, testServerPublicKey(), alice.privateKey) == .None, "sign")
	n, err := encodeRoomLogEntry(add, buffer[:])
	assert(err == .None && n == ROOM_LOG_ENTRY_MIN_BYTES, "expected a minimal entry")
	decoded, decodeErr := decodeRoomLogEntry(buffer[:n], managerBuffer[:])
	assert(decodeErr == .None && decoded.targetUserID == bob.id, "expected a round trip")
	assert(decoded.signature == add.signature, "expected the signature back")

	for length in 0 ..< n {
		_, lengthErr := decodeRoomLogEntry(buffer[:length], managerBuffer[:])
		assert(lengthErr != .None, fmt.tprintf("expected %d bytes refused", length))
	}
	_, decodeErr = decodeRoomLogEntry(buffer[:n + 1], managerBuffer[:])
	assert(decodeErr == .TrailingBytes, fmt.tprintf("expected TrailingBytes, got %v", decodeErr))

	byteCase :: proc(data: []u8, offset: int, value: u8) -> RoomLogError {
		copied: [ROOM_LOG_ENTRY_MAX_BYTES]u8
		copy(copied[:], data)
		copied[offset] = value
		managers: [ROOM_LOG_MANAGERS_MAX]RoomLogManager
		_, err := decodeRoomLogEntry(copied[:len(data)], managers[:])
		return err
	}
	entry := buffer[:n]
	assert(byteCase(entry, 0, 2) == .UnsupportedFormat, "format 2")
	assert(byteCase(entry, 49, 0) == .UnknownAction, "action 0")
	assert(byteCase(entry, 49, 8) == .UnknownAction, "action 8")
	assert(byteCase(entry, 138, 1) == .BadSettings, "settings on an Add")
	assert(byteCase(entry, 138, 2) == .BadSettings, "settings flag 2")
	assert(byteCase(entry, 1, 0) == .BadRoomID, "room 0")
	assert(byteCase(entry, 9, 0) == .BadVersion, "version 0")
	assert(byteCase(entry, 50, 0) == .BadTarget, "target 0")
	assert(byteCase(entry, 57, 0x80) == .BadUserID, "negative target")
	assert(byteCase(entry, 97, 0x80) == .BadUserID, "negative actor")

	// Create settings.
	managers := [2]RoomLogManager{{alice.id, alice.publicKey}, {bob.id, bob.publicKey}}
	create := RoomLogEntry {
		roomID            = TEST_ROOM_ID,
		version           = 1,
		action            = .Create,
		targetUserID      = alice.id,
		targetIdentityKey = alice.publicKey,
		actorUserID       = alice.id,
		settings          = {
			access = .AdminInvite,
			historyVisibility = .FromJoin,
			creatorJoins = true,
			managers = managers[:],
		},
	}
	n, err = encodeRoomLogEntry(create, buffer[:])
	assert(err == .None, "expected a Create to encode")
	createBytes := buffer[:n]
	assert(byteCase(createBytes, 139, 1) == .BadAccess, "access Public")
	assert(byteCase(createBytes, 139, 4) == .BadAccess, "access 4")
	assert(byteCase(createBytes, 140, 0) == .BadHistoryVisibility, "history 0")
	assert(byteCase(createBytes, 140, 3) == .BadHistoryVisibility, "history 3")
	assert(byteCase(createBytes, 141, 2) == .BadSettings, "creatorJoins 2")
	assert(byteCase(createBytes, 142, 3) == .Truncated, "three managers claimed")
	assert(byteCase(createBytes, 142, 1) == .TrailingBytes, "one manager claimed")
	assert(byteCase(createBytes, 142, 0) == .TrailingBytes, "no managers claimed")
	assert(byteCase(createBytes, 143, 1) == .TooManyManagers, "257 managers claimed")
	assert(byteCase(createBytes, 144 + 40, TEST_ALICE_ID) == .DuplicateManager, "duplicate")
	assert(byteCase(createBytes, 144, 0) == .BadUserID, "manager 0")
	assert(byteCase(createBytes, 49, u8(RoomLogAction.Add)) == .BadSettings, "Add + settings")
	_, decodeErr = decodeRoomLogEntry(createBytes, managerBuffer[:1])
	assert(decodeErr == .BufferTooSmall, "expected a small manager buffer refused")

	// The encoder refuses what the decoder would.
	invalid := create
	invalid.settings.managers = nil
	_, err = encodeRoomLogEntry(invalid, buffer[:])
	assert(err == .BadSettings, fmt.tprintf("expected a Create without managers, got %v", err))
	duplicates := [2]RoomLogManager{managers[0], managers[0]}
	invalid.settings.managers = duplicates[:]
	_, err = encodeRoomLogEntry(invalid, buffer[:])
	assert(err == .DuplicateManager, "expected duplicate managers refused")
	tooMany: [ROOM_LOG_MANAGERS_MAX + 1]RoomLogManager
	invalid.settings.managers = tooMany[:]
	_, err = encodeRoomLogEntry(invalid, buffer[:])
	assert(err == .TooManyManagers, "expected too many managers refused")
	setAccess := add
	setAccess.action = .SetAccess
	setAccess.settings = {
		access            = .MemberInvite,
		historyVisibility = .FromJoin,
	}
	_, err = encodeRoomLogEntry(setAccess, buffer[:])
	assert(err == .BadTarget, fmt.tprintf("expected SetAccess with a target refused, got %v", err))
	setAccess.targetUserID = 0
	setAccess.targetIdentityKey = {}
	setAccess.settings.creatorJoins = true
	_, err = encodeRoomLogEntry(setAccess, buffer[:])
	assert(err == .BadSettings, "expected SetAccess with creatorJoins refused")
	setAccess.settings.creatorJoins = false
	n, err = encodeRoomLogEntry(setAccess, buffer[:])
	assert(err == .None, "expected a SetAccess to encode")
	_, err = encodeRoomLogEntry(setAccess, buffer[:n - 1])
	assert(err == .BufferTooSmall, "expected BufferTooSmall")
	unsigned := add
	unsigned.actorUserID = 0
	assert(
		signRoomLogEntry(&unsigned, testServerPublicKey(), alice.privateKey) == .Unsigned,
		"expected signing without an actor refused",
	)
}

// ---------------------------------------------------------------------------------------------
// Voice keys (protocol 21, e2ee-voice-design.md 3.1).

@(private = "file")
testVoiceKeyFields :: proc() -> VoiceKeyAADFields {
	sessionLabel := testLabel("haychat-e2ee-test-voice-session")
	fields := VoiceKeyAADFields {
		serverIdentityPublicKey = testServerPublicKey(),
		roomID                  = TEST_ROOM_ID,
		epoch                   = 3,
		senderUserID            = TEST_ALICE_ID,
		generation              = 7,
		createdAtUnix           = TEST_CREATED_AT,
	}
	copy(fields.voiceSessionID[:], sessionLabel[:VOICE_SESSION_ID_SIZE])
	return fields
}

@(private = "file")
testVoiceKey :: proc() -> VoiceKey {
	return VoiceKey(testLabel("haychat-e2ee-test-voice-key"))
}

// The voice key plaintext for fields and key, built by hand from the layout.
@(private = "file")
testVoiceKeyPlaintext :: proc(
	fields: VoiceKeyAADFields,
	key: VoiceKey,
) -> [VOICE_KEY_PLAINTEXT_SIZE]u8 {
	fields := fields
	key := key
	plaintext: [VOICE_KEY_PLAINTEXT_SIZE]u8
	plaintext[0] = 1
	endian.unchecked_put_u64le(plaintext[1:9], u64(i64(fields.roomID)))
	endian.unchecked_put_u64le(plaintext[9:17], u64(i64(fields.epoch)))
	copy(plaintext[17:33], fields.voiceSessionID[:])
	endian.unchecked_put_u32le(plaintext[33:37], fields.generation)
	endian.unchecked_put_u64le(plaintext[37:45], u64(fields.createdAtUnix))
	copy(plaintext[45:], key[:])
	return plaintext
}

// The KAT_VOICE_KEY_ENVELOPE envelope, sealed with the vector's fixed randomness.
@(private = "file")
testSealVectorVoiceKey :: proc(dst: []u8) -> []u8 {
	alice := testUser("alice", TEST_ALICE_ID)
	fields := testVoiceKeyFields()
	plaintext := testVoiceKeyPlaintext(fields, testVoiceKey())
	aad := makeVoiceKeyAAD(fields)
	recipients := [2]EnvelopeRecipient {
		{TEST_BOB_ID, testEncryptionKeyPair("bob").publicKey, nil},
		{TEST_CAROL_ID, testEncryptionKeyPair("carol").publicKey, nil},
	}
	nonceLabel := testLabel("haychat-e2ee-test-voice-nonce")
	nonce: E2EENonce
	copy(nonce[:], nonceLabel[:E2EE_NONCE_SIZE])
	n, err := sealEnvelopeWithRandomness(
		.VoiceKey,
		aad[:],
		plaintext[:],
		recipients[:],
		alice.privateKey,
		MessageKey(testLabel("haychat-e2ee-test-voice-message-key")),
		EncryptionPrivateKeyBytes(testLabel("haychat-e2ee-test-voice-ephemeral")),
		nonce,
		dst,
	)
	assert(err == .None, fmt.tprintf("expected the vector voice key to seal, got %v", err))
	return dst[:n]
}

// alice's envelope around plaintext under the voice key AAD, as version 3, whatever kind and
// plaintext the test needs.
@(private = "file")
testSealRawVoiceKey :: proc(
	kind: EnvelopeKind,
	plaintext: []u8,
	recipients: []EnvelopeRecipient,
	dst: []u8,
) -> []u8 {
	aad := makeVoiceKeyAAD(testVoiceKeyFields())
	n, err := sealEnvelopeV3(
		kind,
		aad[:],
		plaintext,
		recipients,
		testUser("alice", TEST_ALICE_ID).privateKey,
		dst,
	)
	assert(err == .None, fmt.tprintf("expected the raw envelope to seal, got %v", err))
	return dst[:n]
}

// Opens a whole voice key envelope as userID with name's keys, against alice's pin.
@(private = "file")
testOpenVoiceKeyAs :: proc(
	data: []u8,
	fields: VoiceKeyAADFields,
	name: string,
	userID: int,
) -> (
	VoiceKey,
	E2EEError,
) {
	return openVoiceKey(
		data,
		fields,
		testUser("alice", TEST_ALICE_ID).publicKey,
		userID,
		testEncryptionKeyPair(name),
		ownKEMKey = &testKEMKey(name).decapsulation,
	)
}

// The vector pins the AAD and the plaintext, which no envelope version changed. It is a version 1
// envelope, which openEnvelope still reads and openVoiceKey refuses.
@(test)
testVoiceKeyVectorAndRoundTrip :: proc(t: ^testing.T) {
	_ = t
	alice := testUser("alice", TEST_ALICE_ID)
	bob := testUser("bob", TEST_BOB_ID)
	fields := testVoiceKeyFields()
	oldBuffer: [SEALED_ENVELOPE_V1_MAX_BYTES]u8
	vector := testSealVectorVoiceKey(oldBuffer[:])
	assert(testHexEqual(vector, KAT_VOICE_KEY_ENVELOPE), "expected the voice key vector bytes")
	kat: [SEALED_ENVELOPE_V1_MAX_BYTES]u8
	katBytes := testHex(KAT_VOICE_KEY_ENVELOPE, kat[:])
	aad := makeVoiceKeyAAD(fields)
	plaintext := testVoiceKeyPlaintext(fields, testVoiceKey())
	openedBuffer: [SEALED_ENVELOPE_CIPHERTEXT_MAX_BYTES]u8
	read, readErr := openEnvelope(
		katBytes,
		.VoiceKey,
		aad[:],
		alice.publicKey,
		TEST_BOB_ID,
		testEncryptionKeyPair("bob"),
		openedBuffer[:],
	)
	assert(
		readErr == .None && string(read) == string(plaintext[:]),
		fmt.tprintf("expected the vector's plaintext, got %v", readErr),
	)

	// A voice key is never stored, so one in an older format was made now: refused, however good.
	_, err := testOpenVoiceKeyAs(katBytes, fields, "bob", TEST_BOB_ID)
	assert(err == .UnsupportedVersion, fmt.tprintf("version 1: got %v", err))
	recipients := [2]EnvelopeRecipient {
		testRecipient("bob", TEST_BOB_ID),
		testRecipient("carol", TEST_CAROL_ID),
	}
	buffer: [SEALED_ENVELOPE_CORE_MAX_BYTES]u8
	n, sealErr := sealEnvelopeV2(
		.VoiceKey,
		aad[:],
		plaintext[:],
		recipients[:],
		alice.privateKey,
		buffer[:],
	)
	assert(sealErr == .None, fmt.tprintf("expected version 2 to seal, got %v", sealErr))
	_, readErr = openEnvelope(
		buffer[:n],
		.VoiceKey,
		aad[:],
		alice.publicKey,
		TEST_BOB_ID,
		testEncryptionKeyPair("bob"),
		openedBuffer[:],
		ownKEMKey = &testKEMKey("bob").decapsulation,
	)
	assert(readErr == .None, fmt.tprintf("expected a good version 2 envelope, got %v", readErr))
	_, err = testOpenVoiceKeyAs(buffer[:n], fields, "bob", TEST_BOB_ID)
	assert(err == .UnsupportedVersion, fmt.tprintf("version 2: got %v", err))

	// Both recipients open today's with alice's pin; the server's check accepts it.
	voiceKey, keyOK := generateVoiceKey()
	assert(keyOK, "expected a random voice key")
	n, sealErr = sealVoiceKey(fields, voiceKey, recipients[:], alice.privateKey, buffer[:])
	assert(sealErr == .None, fmt.tprintf("expected the voice key to seal, got %v", sealErr))
	sealed := buffer[:n]
	assert(sealed[0] == SEALED_ENVELOPE_V3_VERSION, "expected a version 3 voice key")
	key: VoiceKey
	for recipient in ([2]struct {
			id:   int,
			name: string,
		}{{TEST_BOB_ID, "bob"}, {TEST_CAROL_ID, "carol"}}) {
		key, err = testOpenVoiceKeyAs(sealed, fields, recipient.name, recipient.id)
		assert(
			err == .None && key == voiceKey,
			fmt.tprintf("expected %s to open the voice key, got %v", recipient.name, err),
		)
	}
	decoded, decodeErr := checkEnvelopeV3Structure(sealed)
	assert(decodeErr == .None && decoded.kind == .VoiceKey, "expected a VoiceKey envelope")
	assert(
		verifyVoiceKeyEnvelope(decoded, fields, alice.publicKey) == .None,
		"expected the server's check to accept the voice key",
	)

	// A member without a wrap, and a wrong pin, which fails before any key material is used.
	_, err = testOpenVoiceKeyAs(sealed, fields, "dave", TEST_DAVE_ID)
	assert(err == .NoWrapForRecipient, fmt.tprintf("expected no wrap for dave, got %v", err))
	_, err = openVoiceKey(
		sealed,
		fields,
		bob.publicKey,
		TEST_BOB_ID,
		testEncryptionKeyPair("bob"),
		ownKEMKey = &testKEMKey("bob").decapsulation,
	)
	assert(err == .BadSignature, fmt.tprintf("expected the wrong pin to fail, got %v", err))
	_, err = testOpenVoiceKeyAs(sealed, fields, "carol", TEST_BOB_ID)
	assert(err == .UnknownWrapKey, fmt.tprintf("expected bob's wrap to name his key, got %v", err))

	// Every AAD field is bound: a change to any of them fails the signature.
	tampered: [7]VoiceKeyAADFields
	for &field in tampered {
		field = fields
	}
	tampered[0].serverIdentityPublicKey = bob.publicKey
	tampered[1].roomID += 1
	tampered[2].epoch += 1
	tampered[3].senderUserID = TEST_BOB_ID
	tampered[4].voiceSessionID[0] ~= 1
	tampered[5].generation += 1
	tampered[6].createdAtUnix += 1
	for field, index in tampered {
		_, err = testOpenVoiceKeyAs(sealed, field, "bob", TEST_BOB_ID)
		assert(err == .BadSignature, fmt.tprintf("AAD field %d: BadSignature: %v", index, err))
		assert(
			verifyVoiceKeyEnvelope(decoded, field, alice.publicKey) == .BadSignature,
			fmt.tprintf("AAD field %d: expected the server's check to fail", index),
		)
	}

	// The kind byte and the signature are covered by the signature.
	copied: [SEALED_ENVELOPE_CORE_MAX_BYTES]u8
	data := copied[:len(sealed)]
	copy(data, sealed)
	data[1] = u8(EnvelopeKind.SenderKey)
	_, err = testOpenVoiceKeyAs(data, fields, "bob", TEST_BOB_ID)
	assert(err == .BadSignature, fmt.tprintf("expected a changed kind to fail, got %v", err))
	copy(data, sealed)
	data[len(decoded.core) - 1] ~= 1
	_, err = testOpenVoiceKeyAs(data, fields, "bob", TEST_BOB_ID)
	assert(err == .BadSignature, fmt.tprintf("expected a changed signature to fail, got %v", err))
}

@(test)
testVoiceKeyRefusesWhatItMustNot :: proc(t: ^testing.T) {
	_ = t
	alice := testUser("alice", TEST_ALICE_ID)
	fields := testVoiceKeyFields()
	buffer: [SEALED_ENVELOPE_CORE_MAX_BYTES]u8
	bobOnly := [1]EnvelopeRecipient{testRecipient("bob", TEST_BOB_ID)}

	// The speaker never wraps its own key, and the server refuses an envelope that does.
	withSender := [2]EnvelopeRecipient {
		testRecipient("bob", TEST_BOB_ID),
		testRecipient("alice", TEST_ALICE_ID),
	}
	_, err := sealVoiceKey(fields, testVoiceKey(), withSender[:], alice.privateKey, buffer[:])
	assert(err == .WrongRecipients, fmt.tprintf("expected the sender's wrap refused: %v", err))
	plaintext := testVoiceKeyPlaintext(fields, testVoiceKey())
	sealed := testSealRawVoiceKey(.VoiceKey, plaintext[:], withSender[:], buffer[:])
	decoded, decodeErr := checkEnvelopeV3Structure(sealed)
	assert(decodeErr == .None, "expected the raw envelope to decode")
	assert(
		verifyVoiceKeyEnvelope(decoded, fields, alice.publicKey) == .WrongRecipients,
		"expected the server to refuse a voice key wrapped for its sender",
	)

	// Another kind under the voice key AAD.
	sealed = testSealRawVoiceKey(.SenderKey, plaintext[:], bobOnly[:], buffer[:])
	_, err = testOpenVoiceKeyAs(sealed, fields, "bob", TEST_BOB_ID)
	assert(err == .WrongKind, fmt.tprintf("expected WrongKind, got %v", err))

	// A plaintext that does not repeat the AAD's fields, correctly signed by the sender.
	mismatched: [5]VoiceKeyAADFields
	for &field in mismatched {
		field = fields
	}
	mismatched[0].roomID += 1
	mismatched[1].epoch += 1
	mismatched[2].voiceSessionID[3] ~= 0x40
	mismatched[3].generation += 1
	mismatched[4].createdAtUnix -= 1
	for other, index in mismatched {
		otherPlaintext := testVoiceKeyPlaintext(other, testVoiceKey())
		sealed = testSealRawVoiceKey(.VoiceKey, otherPlaintext[:], bobOnly[:], buffer[:])
		_, err = testOpenVoiceKeyAs(sealed, fields, "bob", TEST_BOB_ID)
		assert(
			err == .MismatchedVoiceKey,
			fmt.tprintf("field %d: expected MismatchedVoiceKey, got %v", index, err),
		)
	}
	// A plaintext of the wrong version or length.
	badVersion := plaintext
	badVersion[0] = 2
	sealed = testSealRawVoiceKey(.VoiceKey, badVersion[:], bobOnly[:], buffer[:])
	_, err = testOpenVoiceKeyAs(sealed, fields, "bob", TEST_BOB_ID)
	assert(err == .BadPlaintext, fmt.tprintf("expected plaintext version 2 refused: %v", err))
	sealed = testSealRawVoiceKey(.VoiceKey, plaintext[:76], bobOnly[:], buffer[:])
	_, err = testOpenVoiceKeyAs(sealed, fields, "bob", TEST_BOB_ID)
	assert(err == .BadPlaintext, fmt.tprintf("expected a short plaintext refused: %v", err))

	// Field rules.
	bad := fields
	bad.roomID = 0
	_, err = sealVoiceKey(bad, testVoiceKey(), bobOnly[:], alice.privateKey, buffer[:])
	assert(err == .BadRoomID, fmt.tprintf("room 0: %v", err))
	bad = fields
	bad.epoch = 0
	_, err = sealVoiceKey(bad, testVoiceKey(), bobOnly[:], alice.privateKey, buffer[:])
	assert(err == .BadEpoch, fmt.tprintf("epoch 0: %v", err))
	bad = fields
	bad.senderUserID = 0
	_, err = sealVoiceKey(bad, testVoiceKey(), bobOnly[:], alice.privateKey, buffer[:])
	assert(err == .BadSenderUserID, fmt.tprintf("sender 0: %v", err))
	_, err = sealVoiceKey(fields, testVoiceKey(), nil, alice.privateKey, buffer[:])
	assert(err == .NoRecipients, fmt.tprintf("no recipients: %v", err))
}

// ---------------------------------------------------------------------------------------------
// Attachments on messages (protocol 27, attachments plan D14-D16). Vectors from
// dev/tools/e2ee-vectors.py (plain_v2_vectors, sealed_attachments_vector).

@(private = "file")
KAT_ROOM_PLAIN_V2_SIGNATURE ::
	"ed41ac41143caf1bdf346ed590d4f090b91125ce53ba19a8e38fc6f6cb21ce0a816133c318358f22" +
	"5c7fdbdb3e5dded5d6f87c7d8196af10718e9a1a0874ae0f"
@(private = "file")
KAT_PLAIN_V2_SIGNATURE ::
	"55d1b3198ab5d8544244f62b6e6ab22d50fe5c8d1144e0a2f7865c68f8e2841750d4a006a72f99cb" +
	"8265b7bb47a0c5e44601e5dd1cfc6230ac7d3fcf7a6f9d04"
@(private = "file")
KAT_SEALED_ATTACHMENTS_PLAINTEXT ::
	"a267636f6e74656e746974776f2066696c65736b6174746163686d656e747382a666626c6f624964" +
	"50bbd408fc31182bb6c38be926949aa33c636b657958200ef59d4a659c8ae94a250062d5b0d0700a" +
	"2b3aa0ae9abf3db5681317e4431e13667368613235365820268443f520c8b79a78386bca6f58ec85" +
	"d5b0b4763636b05d7bd610ca65ba272a6473697a651904d2646e616d656a7265706f72742e706466" +
	"64747970656f6170706c69636174696f6e2f706466a666626c6f624964504238afb03c65a40ba9c9" +
	"f799ee58a25e636b657958201be8b04307ab53e01cec615d3839883ec3fde3fcca22c17b93aa8d36" +
	"479d4a5766736861323536582071b7f675c390c458ae8650e2e2c8ab41c0496e014a3e1db9b6e063" +
	"1425afca3b6473697a651a00011170646e616d657670686f746f206f662074686520636166c3a92e" +
	"6a706764747970656a696d6167652f6a706567"
@(private = "file")
KAT_PLAIN_V3_SIGNATURE ::
	"55d1a61aca9b18cbc16984192c3c8ef6267458576a3840bf6cacefdda9a21cdec1d37354a0cedf38" +
	"dd0d6fbc8d31ff577348ad01cef020a4713c915a21feb000"
@(private = "file")
KAT_ROOM_PLAIN_V3_SIGNATURE ::
	"f82e8cd0886c4795e1861ae9b916b67449ae4635589f31c1b3eacf1c7803c43e362fab32bf6916b2" +
	"a3f2c402babb0908acc23759202cb8d945c9c57ac77b7b0a"
@(private = "file")
KAT_ROOM_PLAIN_V3_LARGEST_SIGNATURE ::
	"25b6e1b0f5060fa89cc0d7bed7ce261c9de19f68aed348ad7e1018693b87e461255495ad808aec60" +
	"774f3d903ab821643c1cecc4de6bb4eaeab2dd7802a7fe08"
@(private = "file")
KAT_SEALED_PICTURE_PLAINTEXT ::
	"a267636f6e74656e746974776f2066696c65736b6174746163686d656e747382a666626c6f624964" +
	"50bbd408fc31182bb6c38be926949aa33c636b657958200ef59d4a659c8ae94a250062d5b0d0700a" +
	"2b3aa0ae9abf3db5681317e4431e13667368613235365820268443f520c8b79a78386bca6f58ec85" +
	"d5b0b4763636b05d7bd610ca65ba272a6473697a651904d2646e616d656a7265706f72742e706466" +
	"64747970656f6170706c69636174696f6e2f706466a866626c6f624964504238afb03c65a40ba9c9" +
	"f799ee58a25e636b657958201be8b04307ab53e01cec615d3839883ec3fde3fcca22c17b93aa8d36" +
	"479d4a5766736861323536582071b7f675c390c458ae8650e2e2c8ab41c0496e014a3e1db9b6e063" +
	"1425afca3b6473697a651a00011170646e616d657670686f746f206f662074686520636166c3a92e" +
	"6a706764747970656a696d6167652f6a706567657769647468190bd066686569676874190fc0"

// The two attachments the vectors use, as plaintext references (the stored blob's hash) and as
// sealed entries (with their file keys).
@(private = "file")
testAttachmentRefs :: proc() -> [2]AttachmentRef {
	refs: [2]AttachmentRef
	for index in 0 ..< 2 {
		blob := testLabel(fmt.tprintf("haychat-e2ee-test-attachment-blob-%d", index + 1))
		copy(refs[index].blobId[:], blob[:ATTACHMENT_BLOB_ID_SIZE])
		refs[index].sha256 = AttachmentSHA256(
			testLabel(fmt.tprintf("haychat-e2ee-test-attachment-sha-%d", index + 1)),
		)
	}
	refs[0].size = 1234
	refs[0].name = "report.pdf"
	refs[0].mediaType = "application/pdf"
	refs[1].size = 70000
	refs[1].name = "photo of the café.jpg"
	refs[1].mediaType = "image/jpeg"
	return refs
}

@(private = "file")
testSealedAttachments :: proc() -> [2]SealedAttachment {
	refs := testAttachmentRefs()
	sealed: [2]SealedAttachment
	for index in 0 ..< 2 {
		sealed[index] = SealedAttachment {
			blobId    = refs[index].blobId,
			key       = AttachmentFileKey(
				testLabel(fmt.tprintf("haychat-e2ee-test-attachment-key-%d", index + 1)),
			),
			sha256    = refs[index].sha256,
			size      = refs[index].size,
			name      = refs[index].name,
			mediaType = refs[index].mediaType,
		}
	}
	return sealed
}

@(test)
testPlaintextRoomMessageV2Signature :: proc(t: ^testing.T) {
	_ = t
	alice := testUser("alice", TEST_ALICE_ID)
	label := testLabel("haychat-e2ee-test-room-plain-client-message-id")
	fields := PlaintextRoomMessageFields {
		serverIdentityPublicKey = testServerPublicKey(),
		roomID                  = TEST_ROOM_ID,
		senderUserID            = TEST_ALICE_ID,
	}
	copy(fields.clientMessageID[:], label[:CLIENT_MESSAGE_ID_SIZE])
	refs := testAttachmentRefs()
	signature, ok := signPlaintextRoomMessage(fields, "two files", alice.privateKey, refs[:])
	assert(ok, "expected the room message with attachments to sign")
	assert(
		testHexEqual(signature[:], KAT_ROOM_PLAIN_V2_SIGNATURE),
		"expected the v2 vector signature",
	)
	assert(
		verifyPlaintextRoomMessage(fields, "two files", alice.publicKey, signature, refs[:]),
		"expected the v2 signature to verify",
	)
	// The label follows the count: without attachments the same bytes do not verify, and a v1
	// signature does not verify with attachments added.
	assert(
		!verifyPlaintextRoomMessage(fields, "two files", alice.publicKey, signature),
		"expected stripped attachments to fail",
	)
	v1, v1OK := signPlaintextRoomMessage(fields, "two files", alice.privateKey)
	assert(v1OK, "expected the v1 message to sign")
	assert(
		!verifyPlaintextRoomMessage(fields, "two files", alice.publicKey, v1, refs[:]),
		"expected added attachments to fail a v1 signature",
	)
	testAttachmentRefTampering(
		t,
		proc(refs: []AttachmentRef, content: string, signature: SignatureBytes) -> bool {
			alice := testUser("alice", TEST_ALICE_ID)
			label := testLabel("haychat-e2ee-test-room-plain-client-message-id")
			fields := PlaintextRoomMessageFields {
				serverIdentityPublicKey = testServerPublicKey(),
				roomID                  = TEST_ROOM_ID,
				senderUserID            = TEST_ALICE_ID,
			}
			copy(fields.clientMessageID[:], label[:CLIENT_MESSAGE_ID_SIZE])
			return verifyPlaintextRoomMessage(fields, content, alice.publicKey, signature, refs)
		},
		"two files",
		signature,
	)
	// The fields prefix is still covered.
	changed := fields
	changed.roomID += 1
	assert(
		!verifyPlaintextRoomMessage(changed, "two files", alice.publicKey, signature, refs[:]),
		"expected another room to fail",
	)
	changed = fields
	changed.clientMessageID[0] ~= 1
	assert(
		!verifyPlaintextRoomMessage(changed, "two files", alice.publicKey, signature, refs[:]),
		"expected another client message ID to fail",
	)
	// Empty content is allowed with attachments only; bad references never sign.
	_, ok = signPlaintextRoomMessage(fields, "", alice.privateKey, refs[:1])
	assert(ok, "expected empty content with an attachment to sign")
	_, ok = signPlaintextRoomMessage(fields, "", alice.privateKey)
	assert(!ok, "expected empty content without attachments to be refused")
	bad := refs
	bad[1].blobId = bad[0].blobId
	_, ok = signPlaintextRoomMessage(fields, "x", alice.privateKey, bad[:])
	assert(!ok, "expected duplicate blob IDs to be refused")
	bad = refs
	bad[0].name = "a/b"
	_, ok = signPlaintextRoomMessage(fields, "x", alice.privateKey, bad[:])
	assert(!ok, "expected a name with a separator to be refused")
}

// Every signed attachment field: changing any one fails verify, and so do a dropped, an added
// or a reordered attachment, and other content. removed is not signed.
@(private = "file")
testAttachmentRefTampering :: proc(
	t: ^testing.T,
	verify: proc(refs: []AttachmentRef, content: string, signature: SignatureBytes) -> bool,
	content: string,
	signature: SignatureBytes,
) {
	_ = t
	refs := testAttachmentRefs()
	assert(verify(refs[:], content, signature), "expected the untouched references to verify")
	for field in 0 ..< 5 {
		for index in 0 ..< 2 {
			changed := refs
			switch field {
			case 0:
				changed[index].blobId[3] ~= 0x40
			case 1:
				changed[index].sha256[31] ~= 0x01
			case 2:
				changed[index].size += 1
			case 3:
				changed[index].name = "report.pdF"
			case 4:
				changed[index].mediaType = "application/octet-stream"
			}
			assert(
				!verify(changed[:], content, signature),
				fmt.tprintf("expected field %d of attachment %d to be signed", field, index),
			)
		}
	}
	assert(!verify(refs[:1], content, signature), "expected a dropped attachment to fail")
	swapped := [2]AttachmentRef{refs[1], refs[0]}
	assert(!verify(swapped[:], content, signature), "expected reordered attachments to fail")
	extra := [3]AttachmentRef{refs[0], refs[1], refs[1]}
	extra[2].blobId[0] ~= 0xFF
	assert(!verify(extra[:], content, signature), "expected an added attachment to fail")
	assert(!verify(refs[:], "other", signature), "expected other content to fail")
	removed := refs
	removed[0].removed = true
	removed[0].removalKind = .Missing
	assert(
		verify(removed[:], content, signature),
		"expected removed and removalKind not to be signed",
	)
}

@(test)
testPlaintextDirectMessageV2Signature :: proc(t: ^testing.T) {
	_ = t
	alice := testUser("alice", TEST_ALICE_ID)
	bob := testUser("bob", TEST_BOB_ID)
	fields := testPlaintextFields()
	refs := testAttachmentRefs()
	signature, ok := signPlaintextDirectMessage(fields, "", alice.privateKey, refs[:1])
	assert(ok, "expected the fallback with an attachment and no text to sign")
	assert(testHexEqual(signature[:], KAT_PLAIN_V2_SIGNATURE), "expected the v2 vector")
	assert(
		verifyPlaintextDirectMessage(fields, "", alice.publicKey, signature, refs[:1]),
		"expected the v2 fallback to verify",
	)
	assert(
		!verifyPlaintextDirectMessage(fields, "", bob.publicKey, signature, refs[:1]),
		"expected another signer to fail",
	)
	changed := fields
	changed.recipientUserID = TEST_ALICE_ID + 100
	assert(
		!verifyPlaintextDirectMessage(changed, "", alice.publicKey, signature, refs[:1]),
		"expected another recipient to fail",
	)
	// Every field of a two-attachment direct message is signed too.
	two, twoOK := signPlaintextDirectMessage(fields, "two files", alice.privateKey, refs[:])
	assert(twoOK, "expected two attachments to sign")
	testAttachmentRefTampering(
		t,
		proc(refs: []AttachmentRef, content: string, signature: SignatureBytes) -> bool {
			alice := testUser("alice", TEST_ALICE_ID)
			return verifyPlaintextDirectMessage(
				testPlaintextFields(),
				content,
				alice.publicKey,
				signature,
				refs,
			)
		},
		"two files",
		two,
	)
	// A room message's v2 signature over the same body is not a direct message's.
	roomFields := PlaintextRoomMessageFields {
		serverIdentityPublicKey = fields.serverIdentityPublicKey,
		roomID                  = TEST_BOB_ID,
		senderUserID            = TEST_ALICE_ID,
		clientMessageID         = fields.clientMessageID,
	}
	roomSignature, roomOK := signPlaintextRoomMessage(
		roomFields,
		"two files",
		alice.privateKey,
		refs[:],
	)
	assert(roomOK, "expected the room message to sign")
	assert(
		!verifyPlaintextDirectMessage(fields, "two files", alice.publicKey, roomSignature, refs[:]),
		"expected the room label to fail as a direct message",
	)
}

// The references of the v3 vectors (protocol 52, #142): a PDF without a size and a photo with one.
@(private = "file")
testPictureRefs :: proc() -> [2]AttachmentRef {
	refs := testAttachmentRefs()
	refs[1].width = 3024
	refs[1].height = 4032
	return refs
}

// A message with a picture's size: the vectors, both numbers of every file signed, one form for
// each message (none of the older labels verifies it, and it verifies no older message), and
// nothing signed that attachmentPictureSizeIsValid refuses.
@(test)
testPlaintextMessageV3Signature :: proc(t: ^testing.T) {
	_ = t
	alice := testUser("alice", TEST_ALICE_ID)
	label := testLabel("haychat-e2ee-test-room-plain-client-message-id")
	room := PlaintextRoomMessageFields {
		serverIdentityPublicKey = testServerPublicKey(),
		roomID                  = TEST_ROOM_ID,
		senderUserID            = TEST_ALICE_ID,
	}
	copy(room.clientMessageID[:], label[:CLIENT_MESSAGE_ID_SIZE])
	direct := testPlaintextFields()
	refs := testPictureRefs()
	without := testAttachmentRefs()

	signature, ok := signPlaintextRoomMessage(room, "two files", alice.privateKey, refs[:])
	assert(ok, "expected a message with a picture's size to sign")
	assert(testHexEqual(signature[:], KAT_ROOM_PLAIN_V3_SIGNATURE), "expected the v3 vector")
	directSignature, directOK := signPlaintextDirectMessage(direct, "", alice.privateKey, refs[1:])
	assert(directOK, "expected a direct message with a picture's size to sign")
	assert(
		testHexEqual(directSignature[:], KAT_PLAIN_V3_SIGNATURE),
		"expected the v3 vector of a direct message",
	)
	assert(
		verifyPlaintextRoomMessage(room, "two files", alice.publicKey, signature, refs[:]) &&
		verifyPlaintextDirectMessage(direct, "", alice.publicKey, directSignature, refs[1:]),
		"expected both to verify",
	)

	// A server that takes the size away, changes it, turns it, or gives one to the other file.
	Size :: [2]u16
	sizes := [?][2]Size {
		{{0, 0}, {0, 0}},
		{{0, 0}, {3025, 4032}},
		{{0, 0}, {3024, 4031}},
		{{0, 0}, {4032, 3024}},
		{{3024, 4032}, {0, 0}},
		{{1, 1}, {3024, 4032}},
	}
	for size, index in sizes {
		changed := refs
		for &ref, file in changed {
			ref.width, ref.height = size[file].x, size[file].y
		}
		assert(
			!verifyPlaintextRoomMessage(room, "two files", alice.publicKey, signature, changed[:]),
			fmt.tprintf("expected the room message's sizes %d to fail", index),
		)
		assert(
			!verifyPlaintextDirectMessage(
				direct,
				"",
				alice.publicKey,
				directSignature,
				changed[1:],
			) ||
			changed[1] == refs[1], // the last case changes only the other file
			fmt.tprintf("expected the direct message's size %d to fail", index),
		)
	}
	// And one that adds a size to a message signed without.
	older, olderOK := signPlaintextRoomMessage(room, "two files", alice.privateKey, without[:])
	assert(olderOK, "expected a message without a size to sign")
	assert(
		testHexEqual(older[:], KAT_ROOM_PLAIN_V2_SIGNATURE),
		"expected files without a size to keep the v2 bytes",
	)
	assert(
		!verifyPlaintextRoomMessage(room, "two files", alice.publicKey, older, refs[:]),
		"expected an added size to fail",
	)

	// The picture may be any of the files: one before a file without a size counts as well.
	first := without
	first[0].width, first[0].height = 640, 480
	signature, ok = signPlaintextRoomMessage(room, "two files", alice.privateKey, first[:])
	assert(ok, "expected a message with the picture first to sign")
	assert(
		verifyPlaintextRoomMessage(room, "two files", alice.publicKey, signature, first[:]) &&
		!verifyPlaintextRoomMessage(room, "two files", alice.publicKey, signature, without[:]),
		"expected the first file's size signed",
	)

	// Every other field is signed under the new labels as well.
	signature, ok = signPlaintextRoomMessage(room, "two files", alice.privateKey, refs[:])
	assert(ok, "expected the message to sign again")
	refs[0].name = "report.pdF"
	assert(
		!verifyPlaintextRoomMessage(room, "two files", alice.publicKey, signature, refs[:]),
		"expected a changed name to fail",
	)

	// Four files with every field at its largest fill the body exactly.
	text: [CHAT_MESSAGE_MAX_BYTES]u8
	for &value in text {
		value = 'y'
	}
	name: [ATTACHMENT_NAME_MAX_BYTES]u8
	for &value in name {
		value = 'n'
	}
	kind: [ATTACHMENT_MEDIA_TYPE_MAX_BYTES]u8
	for &value in kind {
		value = 't'
	}
	kind[50] = '/'
	largest: [ATTACHMENTS_PER_MESSAGE_MAX]AttachmentRef
	for &ref, index in largest {
		ref = without[0]
		ref.blobId[0] = u8(index + 1)
		ref.size = max(u64)
		ref.name = string(name[:])
		ref.mediaType = string(kind[:])
		ref.width = max(u16)
		ref.height = max(u16)
	}
	signature, ok = signPlaintextRoomMessage(room, string(text[:]), alice.privateKey, largest[:])
	assert(ok, "expected the largest message to sign")
	assert(
		testHexEqual(signature[:], KAT_ROOM_PLAIN_V3_LARGEST_SIGNATURE),
		"expected the vector of the largest message",
	)

	// Half a size is no size.
	half := testPictureRefs()
	half[1].height = 0
	_, ok = signPlaintextRoomMessage(room, "x", alice.privateKey, half[:])
	assert(!ok, "expected half a size to be refused in a room")
	_, ok = signPlaintextDirectMessage(direct, "x", alice.privateKey, half[:])
	assert(!ok, "expected half a size to be refused in a direct message")
}

// A picture's size in a sealed message: the vector, both ways, and what the decoder makes of a
// size that is not valid.
@(test)
testSealedPictureSize :: proc(t: ^testing.T) {
	_ = t
	sealed := testSealedAttachments()
	sealed[1].width = 3024
	sealed[1].height = 4032
	buffer: [DIRECT_MESSAGE_PLAINTEXT_MAX_SIZE]u8
	n, ok := encodeSealedMessagePlaintext("two files", sealed[:], buffer[:])
	assert(ok, "expected a picture's size to encode")
	assert(testHexEqual(buffer[:n], KAT_SEALED_PICTURE_PLAINTEXT), "expected the vector")
	decoded, err := decodeSealedDirectMessagePlaintext(buffer[:n])
	defer SealedDirectMessagePlaintext_deinit(&decoded)
	assert(err == .None, fmt.tprintf("expected the vector to decode, got %v", err))
	assert(
		decoded.attachments[0].width == 0 &&
		decoded.attachments[0].height == 0 &&
		decoded.attachments[1].width == 3024 &&
		decoded.attachments[1].height == 4032,
		"expected the picture's size, and none for the other file",
	)
	half := sealed
	half[1].width = 0
	_, ok = encodeSealedMessagePlaintext("two files", half[:], buffer[:])
	assert(!ok, "expected half a size not to be sent")

	// Another client's entries. The keys may come in any order.
	Entry :: struct {
		height: u64,
		blobId: [16]u8,
		key:    [32]u8,
		sha256: [32]u8,
		size:   u64,
		name:   string,
		type:   string,
		width:  i64,
	}
	Message :: struct {
		content:     string,
		attachments: [1]Entry,
	}
	Case :: struct {
		width:  i64,
		height: u64,
		shown:  [2]u16,
	}
	cases := [?]Case {
		{640, 480, {640, 480}},
		{1, 65_535, {1, 65_535}},
		{65_536, 480, {}},
		{640, 65_536, {}},
		{640, 0, {}},
		{0, 480, {}},
		{0, 0, {}},
		{max(i64), max(u64), {}},
	}
	for entry, index in cases {
		message := Message {
			content = "a picture",
			attachments = {
				{
					height = entry.height,
					blobId = sealed[0].blobId,
					key = transmute([32]u8)sealed[0].key,
					sha256 = sealed[0].sha256,
					size = 9,
					name = "a.png",
					type = "image/png",
					width = entry.width,
				},
			},
		}
		encoded, marshalErr := cbor.marshal(message)
		defer delete(encoded)
		assert(marshalErr == nil, "expected the entry to encode")
		other, otherErr := decodeSealedDirectMessagePlaintext(encoded)
		defer SealedDirectMessagePlaintext_deinit(&other)
		assert(
			otherErr == .None && len(other.attachments) == 1,
			fmt.tprintf("expected the file of case %d to stay, got %v", index, otherErr),
		)
		assert(
			[2]u16{other.attachments[0].width, other.attachments[0].height} == entry.shown &&
			other.attachments[0].name == "a.png",
			fmt.tprintf("expected the size %v of case %d", entry.shown, index),
		)
	}
	// A side that is no unsigned integer is malformed, like a size that is none.
	negative := Message {
		content = "a picture",
		attachments = {{blobId = {0 = 1}, name = "a", type = "a/b", width = -640, height = 480}},
	}
	encoded, marshalErr := cbor.marshal(negative)
	defer delete(encoded)
	assert(marshalErr == nil, "expected the negative side to encode")
	_, err = decodeSealedDirectMessagePlaintext(encoded)
	assert(err == .BadPlaintext, fmt.tprintf("expected a negative side refused, got %v", err))
}

@(test)
testSealedPlaintextWithAttachments :: proc(t: ^testing.T) {
	_ = t
	sealed := testSealedAttachments()
	buffer: [DIRECT_MESSAGE_PLAINTEXT_MAX_SIZE]u8
	n, ok := encodeSealedMessagePlaintext("two files", sealed[:], buffer[:])
	assert(ok, "expected the plaintext with attachments to encode")
	assert(
		testHexEqual(buffer[:n], KAT_SEALED_ATTACHMENTS_PLAINTEXT),
		"expected the canonical vector",
	)
	decoded, err := decodeSealedDirectMessagePlaintext(buffer[:n])
	defer SealedDirectMessagePlaintext_deinit(&decoded)
	assert(err == .None, fmt.tprintf("expected the vector to decode, got %v", err))
	assert(decoded.content == "two files" && len(decoded.attachments) == 2, "expected both back")
	for attachment, index in decoded.attachments {
		want := sealed[index]
		assert(
			attachment.blobId == want.blobId &&
			attachment.key == want.key &&
			attachment.sha256 == want.sha256 &&
			attachment.size == want.size &&
			attachment.name == want.name &&
			attachment.mediaType == want.mediaType,
			fmt.tprintf("expected attachment %d back unchanged", index),
		)
	}

	// Empty content only with attachments (D15).
	n, ok = encodeSealedMessagePlaintext("", sealed[:1], buffer[:])
	assert(ok, "expected empty content with an attachment to encode")
	emptyDecoded, emptyErr := decodeSealedDirectMessagePlaintext(buffer[:n])
	defer SealedDirectMessagePlaintext_deinit(&emptyDecoded)
	assert(
		emptyErr == .None && emptyDecoded.content == "" && len(emptyDecoded.attachments) == 1,
		"expected empty content with one attachment to decode",
	)
	_, ok = encodeSealedMessagePlaintext("", nil, buffer[:])
	assert(!ok, "expected empty content without attachments to be refused")

	// The encoder refuses what a message may not carry.
	five: [5]SealedAttachment
	for &entry, index in five {
		entry = sealed[0]
		entry.blobId[0] = u8(index + 1)
	}
	_, ok = encodeSealedMessagePlaintext("x", five[:], buffer[:])
	assert(!ok, "expected five attachments to be refused")
	duplicate := [2]SealedAttachment{sealed[0], sealed[0]}
	_, ok = encodeSealedMessagePlaintext("x", duplicate[:], buffer[:])
	assert(!ok, "expected a repeated blob ID to be refused")
	badType := sealed
	badType[0].mediaType = "pdf"
	_, ok = encodeSealedMessagePlaintext("x", badType[:], buffer[:])
	assert(!ok, "expected a media type without a subtype to be refused")
	badName := sealed
	badName[1].name = "\x07bell"
	_, ok = encodeSealedMessagePlaintext("x", badName[:], buffer[:])
	assert(!ok, "expected a control character in a name to be refused")

	// The largest plaintext still fits the envelope and a sealed room message.
	text: [CHAT_MESSAGE_MAX_BYTES]u8
	for &value in text {
		value = 'y'
	}
	longName: [ATTACHMENT_NAME_MAX_BYTES]u8
	for &value in longName {
		value = 'n'
	}
	longType: [ATTACHMENT_MEDIA_TYPE_MAX_BYTES]u8
	for &value in longType {
		value = 't'
	}
	longType[50] = '/'
	largest: [ATTACHMENTS_PER_MESSAGE_MAX]SealedAttachment
	for &entry, index in largest {
		entry = sealed[0]
		entry.blobId[0] = u8(index + 1)
		entry.size = max(u64)
		entry.name = string(longName[:])
		entry.mediaType = string(longType[:])
		entry.width = max(u16)
		entry.height = max(u16)
	}
	n, ok = encodeSealedMessagePlaintext(string(text[:]), largest[:], buffer[:])
	assert(ok, "expected the largest plaintext to encode")
	assert(n == DIRECT_MESSAGE_PLAINTEXT_MAX_SIZE, fmt.tprintf("expected the maximum, got %d", n))
	assert(
		sealedEnvelopeSize(2, n) <= SEALED_ENVELOPE_V1_MAX_BYTES &&
		sealedRoomMessageSize(n) <= SEALED_ROOM_MESSAGE_MAX_BYTES,
		"expected the largest plaintext to fit an envelope and a sealed room message",
	)
	fields := testDirectMessageFields()
	alice := testUser("alice", TEST_ALICE_ID)
	aliceKeys := testEncryptionKeyPair("alice")
	bobKeys := testEncryptionKeyPair("bob")
	envelope: [SEALED_DIRECT_MESSAGE_ENVELOPE_MAX_BYTES]u8
	bobKEM := testKEMKey("bob")
	sealedLength, sealErr := sealDirectMessage(
		fields,
		string(text[:]),
		{
			{fields.senderUserID, aliceKeys.publicKey, &testKEMKey("alice").encapsulation},
			{fields.recipientUserID, bobKeys.publicKey, &bobKEM.encapsulation},
		},
		alice.privateKey,
		envelope[:],
		largest[:],
	)
	assert(sealErr == .None, fmt.tprintf("expected the largest message to seal, got %v", sealErr))
	opened, openErr := openDirectMessage(
		envelope[:sealedLength],
		fields,
		TEST_BOB_ID,
		bobKeys,
		ownKEMKey = &bobKEM.decapsulation,
	)
	defer SealedDirectMessagePlaintext_deinit(&opened)
	assert(
		openErr == .None && len(opened.attachments) == ATTACHMENTS_PER_MESSAGE_MAX,
		fmt.tprintf("expected the attachments to open, got %v", openErr),
	)
	assert(opened.attachments[3].size == max(u64), "expected the largest size back")
}

@(test)
testSealedAttachmentsStrictReader :: proc(t: ^testing.T) {
	_ = t
	sealed := testSealedAttachments()
	buffer: [DIRECT_MESSAGE_PLAINTEXT_MAX_SIZE]u8
	n, ok := encodeSealedMessagePlaintext("a", sealed[:1], buffer[:])
	assert(ok, "expected one attachment to encode")
	canonical := buffer[:n]
	// The entry starts after A2 "content" "a" "attachments" 81: 1 + 8 + 2 + 12 + 1.
	entry := 24
	assert(canonical[entry] == 0xA6, "expected the entry map at its offset")

	refusals := make([dynamic][]u8, context.temp_allocator)
	mutate :: proc(source: []u8, offset: int, value: u8) -> []u8 {
		copied := make([]u8, len(source), context.temp_allocator)
		copy(copied, source)
		copied[offset] = value
		return copied
	}
	// Not an array; an empty array; an array of five.
	attachmentsValue := entry - 1
	append(&refusals, mutate(canonical, attachmentsValue, 0xA1))
	append(&refusals, mutate(canonical, attachmentsValue, 0x80))
	append(&refusals, mutate(canonical, attachmentsValue, 0x85))
	// An entry with five keys (one missing) and with seven (a repeated one runs off the end).
	append(&refusals, mutate(canonical, entry, 0xA5))
	append(&refusals, mutate(canonical, entry, 0xA7))
	// blobId as 15 bytes and as text; key as text.
	append(&refusals, mutate(canonical, entry + 7, 0x4F))
	append(&refusals, mutate(canonical, entry + 7, 0x70))
	keyValue := entry + 1 + 7 + 17 + 4
	append(&refusals, mutate(canonical, keyValue, 0x78))
	// size as a negative integer.
	sizeValue := entry + 1 + 7 + 17 + 4 + 34 + 7 + 34 + 5
	append(&refusals, mutate(canonical, sizeValue, 0x39))
	// A control character in the name.
	nameValue := sizeValue + 3 + 5
	append(&refusals, mutate(canonical, nameValue + 1, 0x01))
	// Trailing bytes.
	trailing := make([]u8, len(canonical) + 1, context.temp_allocator)
	copy(trailing, canonical)
	append(&refusals, trailing)
	for data, index in refusals {
		_, err := decodeSealedDirectMessagePlaintext(data)
		assert(err == .BadPlaintext, fmt.tprintf("expected refusal %d, got %v", index, err))
	}

	// Unknown keys inside an entry are skipped.
	Later :: struct {
		blobId:  [16]u8,
		key:     [32]u8,
		sha256:  [32]u8,
		size:    u64,
		name:    string,
		type:    string,
		preview: [3]int,
	}
	Message :: struct {
		content:     string,
		attachments: [1]Later,
	}
	later := Message {
		content = "later",
		attachments = {
			{
				blobId = sealed[0].blobId,
				key = transmute([32]u8)sealed[0].key,
				sha256 = sealed[0].sha256,
				size = 9,
				name = "a.txt",
				type = "text/plain",
				preview = {1, 2, 3},
			},
		},
	}
	encoded, marshalErr := cbor.marshal(later)
	defer delete(encoded)
	assert(marshalErr == nil, "expected the later plaintext to encode")
	decoded, err := decodeSealedDirectMessagePlaintext(encoded)
	defer SealedDirectMessagePlaintext_deinit(&decoded)
	assert(
		err == .None && len(decoded.attachments) == 1 && decoded.attachments[0].name == "a.txt",
		fmt.tprintf("expected an unknown entry key to be skipped, got %v", err),
	)
}

@(test)
testAttachmentRefValidation :: proc(t: ^testing.T) {
	_ = t
	refs := testAttachmentRefs()
	assert(attachmentRefsAreValid(refs[:], sealed = false), "expected plaintext refs to pass")
	assert(!attachmentRefsAreValid(refs[:], sealed = true), "expected full refs to fail sealed")
	outer := [1]AttachmentRef{{blobId = refs[0].blobId, size = 77}}
	assert(attachmentRefsAreValid(outer[:], sealed = true), "expected an outer ref to pass")
	assert(!attachmentRefsAreValid(outer[:], sealed = false), "expected it to fail plaintext")
	outer[0].removed = true
	assert(!attachmentRefsAreValid(outer[:], sealed = true), "expected removed from a client")
	assert(
		attachmentRefsAreValid(outer[:], sealed = true, fromServer = true),
		"expected removed from the server",
	)
	outer[0].removed = false
	outer[0].removalKind = .Admin
	assert(
		!attachmentRefsAreValid(outer[:], sealed = true),
		"expected a removal kind from a client to be refused",
	)
	outer[0].removalKind = .Unknown
	// A picture's size: both sides or none (protocol 52), and never outside the seal.
	for size in ([?][2]u16{{1, 1}, {65_535, 65_535}, {3024, 4032}}) {
		refs[1].width, refs[1].height = size.x, size.y
		assert(attachmentRefsAreValid(refs[:], sealed = false), fmt.tprintf("expected %v", size))
	}
	for size in ([?][2]u16{{0, 480}, {640, 0}}) {
		refs[1].width, refs[1].height = size.x, size.y
		assert(
			!attachmentRefsAreValid(refs[:], sealed = false) &&
			!attachmentRefsAreValid(refs[:], sealed = false, fromServer = true),
			fmt.tprintf("expected half a size %v to be refused", size),
		)
	}
	for size in ([?][2]u16{{640, 480}, {640, 0}, {0, 480}}) {
		outer[0].width, outer[0].height = size.x, size.y
		assert(
			!attachmentRefsAreValid(outer[:], sealed = true) &&
			!attachmentRefsAreValid(outer[:], sealed = true, fromServer = true),
			fmt.tprintf("expected a sealed message's outer size %v to be refused", size),
		)
	}
	outer[0].width, outer[0].height = 0, 0
	outer[0].size = 0
	assert(!attachmentRefsAreValid(outer[:], sealed = true), "expected size 0 to fail")
	for name in ([?]string{"", ".", "..", "a/b", "a\\b", "tab\there", "del\x7f", "c1\u0085"}) {
		assert(!attachmentNameIsValid(name), fmt.tprintf("expected %q to be refused", name))
	}
	long: [ATTACHMENT_NAME_MAX_BYTES + 1]u8
	for &value in long {
		value = 'a'
	}
	assert(attachmentNameIsValid(string(long[:ATTACHMENT_NAME_MAX_BYTES])), "expected 255 bytes")
	assert(!attachmentNameIsValid(string(long[:])), "expected 256 bytes to be refused")
	assert(attachmentNameIsValid(".hidden file (1).tar.gz"), "expected an ordinary name")
	for mediaType in ([?]string{"image/png", "application/vnd.ms-excel", "text/x-c++src"}) {
		assert(attachmentMediaTypeIsValid(mediaType), fmt.tprintf("expected %s", mediaType))
	}
	for mediaType in ([?]string{"", "png", "/png", "image/", "image/png; q=1", "a/b/c", "é/x"}) {
		assert(
			!attachmentMediaTypeIsValid(mediaType),
			fmt.tprintf("expected %q refused", mediaType),
		)
	}
	assert(messageContentLengthIsValid(0, 1), "expected empty content with one attachment")
	assert(!messageContentLengthIsValid(0, 0), "expected empty content alone to be refused")
	assert(!messageContentLengthIsValid(1, 5), "expected five attachments to be refused")
	assert(!messageContentLengthIsValid(CHAT_MESSAGE_MAX_BYTES + 1, 1), "expected too long")
}

// ── Signed edits and deletes (protocol 30, #76) ─────────────────────────────────────────────
// dev/tools/e2ee-vectors.py (edit_delete_vectors).

@(private = "file")
KAT_ROOM_EDIT_SIGNATURE ::
	"2506b4f37a7551597bc647b93ee504ee6fb737c274166afc486caa9d496e6c65445698d1e15db76f" +
	"3ba3dc0877d4c32a9d5132e04d967b786086a1e7cd305e0c"
@(private = "file")
KAT_DM_EDIT_SIGNATURE ::
	"216e1591d92a1ecfd097ade31ec76c63a8d997de1e3a173a57d6a16115ca6f2ca1f940c83aed1563" +
	"e8ca606268be1f6a01c333b00fd0ce6d3f62dc4f51dcd803"
@(private = "file")
KAT_ROOM_DELETE_SIGNATURE ::
	"53a8f7ba06470a9cddf4eefb4668e10808ae0d98ea0a739e2c91a9706c36088a711b506ff6f85e5f" +
	"b0225f5b9fab7aa86cce4eb03964c0e8f7f7be18643c5208"
@(private = "file")
KAT_DM_DELETE_SIGNATURE ::
	"81c617f39f2ffdf0e1258258d8327c1b977e86d5430a68f71eb779fd31b5568fa0532685921c4fe4" +
	"f0d674561fe799f076cda7f3aa814c31d8e1a8da0bc8b706"

// The fields of the vectors: room 42 or bob (9) as the conversation, alice (7) the sender, and
// the original and edit IDs from their labels.
@(private = "file")
testMessageChangeFields :: proc(conversationID: int, originalLabel: string) -> MessageChangeFields {
	original := testLabel(originalLabel)
	edit := testLabel("haychat-e2ee-test-edit-client-message-id")
	fields := MessageChangeFields {
		serverIdentityPublicKey = testServerPublicKey(),
		conversationID          = conversationID,
		senderUserID            = TEST_ALICE_ID,
	}
	copy(fields.original[:], original[:CLIENT_MESSAGE_ID_SIZE])
	copy(fields.edit[:], edit[:CLIENT_MESSAGE_ID_SIZE])
	return fields
}

// Every field an edit binds: changing one makes the signature fail.
@(private = "file")
testMessageChangeVariants :: proc(fields: MessageChangeFields) -> [5]MessageChangeFields {
	variants: [5]MessageChangeFields
	for &variant in variants {
		variant = fields
	}
	variants[0].serverIdentityPublicKey[3] ~= 0x01
	variants[1].conversationID += 1
	variants[2].senderUserID = TEST_CAROL_ID
	variants[3].original[5] ~= 0x01
	variants[4].edit[7] ~= 0x01
	return variants
}

@(test)
testRoomMessageEditSignature :: proc(t: ^testing.T) {
	_ = t
	alice := testUser("alice", TEST_ALICE_ID)
	bob := testUser("bob", TEST_BOB_ID)
	fields := testMessageChangeFields(
		TEST_ROOM_ID,
		"haychat-e2ee-test-room-plain-client-message-id",
	)
	signature, ok := signRoomMessageEdit(fields, "room hello, edited", alice.privateKey)
	assert(ok, "expected the room edit to sign")
	assert(testHexEqual(signature[:], KAT_ROOM_EDIT_SIGNATURE), "expected the room edit vector")
	assert(
		verifyRoomMessageEdit(fields, "room hello, edited", alice.publicKey, signature),
		"expected the room edit to verify",
	)
	for variant, index in testMessageChangeVariants(fields) {
		assert(
			!verifyRoomMessageEdit(variant, "room hello, edited", alice.publicKey, signature),
			fmt.tprintf("expected changed field %d to fail", index),
		)
	}
	assert(
		!verifyRoomMessageEdit(fields, "room hello, edited!", alice.publicKey, signature),
		"expected changed content to fail",
	)
	assert(
		!verifyRoomMessageEdit(fields, "room hello, edited", bob.publicKey, signature),
		"expected another sender key to fail",
	)
	// Not a direct message edit, a delete or a new message over the same fields.
	assert(
		!verifyDirectMessageEdit(fields, "room hello, edited", alice.publicKey, signature),
		"expected a room edit not to verify as a DM edit",
	)
	assert(
		!verifyRoomMessageDelete(fields, alice.publicKey, signature),
		"expected a room edit not to verify as a delete",
	)
	assert(
		!verifyPlaintextRoomMessage(
			PlaintextRoomMessageFields {
				serverIdentityPublicKey = fields.serverIdentityPublicKey,
				roomID = TEST_ROOM_ID,
				senderUserID = TEST_ALICE_ID,
				clientMessageID = fields.edit,
			},
			"room hello, edited",
			alice.publicKey,
			signature,
		),
		"expected a room edit not to verify as a new message",
	)
	// An empty edit signs (a message with attachments may lose its text); its shape is the
	// server's to check. Too long, a zero or repeated ID, and bad IDs never sign.
	_, emptyOK := signRoomMessageEdit(fields, "", alice.privateKey)
	assert(emptyOK, "expected an empty edit to sign")
	tooLong := strings.repeat("x", CHAT_MESSAGE_MAX_BYTES + 1, context.temp_allocator)
	_, longOK := signRoomMessageEdit(fields, tooLong, alice.privateKey)
	assert(!longOK, "expected an edit over CHAT_MESSAGE_MAX_BYTES not to sign")
	same := fields
	same.edit = same.original
	_, sameOK := signRoomMessageEdit(same, "x", alice.privateKey)
	assert(!sameOK, "expected an edit reusing the original's ID not to sign")
	zero := fields
	zero.edit = {}
	_, zeroOK := signRoomMessageEdit(zero, "x", alice.privateKey)
	assert(!zeroOK, "expected an edit without its own ID not to sign")
	noRoom := fields
	noRoom.conversationID = 0
	_, noRoomOK := signRoomMessageEdit(noRoom, "x", alice.privateKey)
	assert(!noRoomOK, "expected an edit without a room not to sign")
}

@(test)
testDirectMessageEditSignature :: proc(t: ^testing.T) {
	_ = t
	alice := testUser("alice", TEST_ALICE_ID)
	fields := testMessageChangeFields(TEST_BOB_ID, "haychat-e2ee-test-plain-client-message-id")
	signature, ok := signDirectMessageEdit(fields, "plain hello, edited", alice.privateKey)
	assert(ok, "expected the DM edit to sign")
	assert(testHexEqual(signature[:], KAT_DM_EDIT_SIGNATURE), "expected the DM edit vector")
	assert(
		verifyDirectMessageEdit(fields, "plain hello, edited", alice.publicKey, signature),
		"expected the DM edit to verify",
	)
	for variant, index in testMessageChangeVariants(fields) {
		assert(
			!verifyDirectMessageEdit(variant, "plain hello, edited", alice.publicKey, signature),
			fmt.tprintf("expected changed field %d to fail", index),
		)
	}
	assert(
		!verifyRoomMessageEdit(fields, "plain hello, edited", alice.publicKey, signature),
		"expected a DM edit not to verify as a room edit",
	)
}

@(test)
testMessageDeleteSignatures :: proc(t: ^testing.T) {
	_ = t
	alice := testUser("alice", TEST_ALICE_ID)
	bob := testUser("bob", TEST_BOB_ID)
	room := testMessageChangeFields(TEST_ROOM_ID, "haychat-e2ee-test-room-plain-client-message-id")
	roomSignature, roomOK := signRoomMessageDelete(room, alice.privateKey)
	assert(roomOK, "expected the room delete to sign")
	assert(
		testHexEqual(roomSignature[:], KAT_ROOM_DELETE_SIGNATURE),
		"expected the room delete vector",
	)
	assert(
		verifyRoomMessageDelete(room, alice.publicKey, roomSignature),
		"expected the room delete to verify",
	)
	// The edit ID is not part of a delete.
	otherEdit := room
	otherEdit.edit = {}
	assert(
		verifyRoomMessageDelete(otherEdit, alice.publicKey, roomSignature),
		"expected a delete to ignore the edit ID",
	)
	variants := testMessageChangeVariants(room)
	for variant, index in variants[:4] {
		assert(
			!verifyRoomMessageDelete(variant, alice.publicKey, roomSignature),
			fmt.tprintf("expected changed field %d to fail", index),
		)
	}
	assert(
		!verifyRoomMessageDelete(room, bob.publicKey, roomSignature),
		"expected another sender key to fail",
	)
	assert(
		!verifyRoomMessageDelete(room, alice.publicKey, SignatureBytes{}),
		"expected a zero signature (the server's delete) not to verify",
	)

	direct := testMessageChangeFields(TEST_BOB_ID, "haychat-e2ee-test-plain-client-message-id")
	directSignature, directOK := signDirectMessageDelete(direct, alice.privateKey)
	assert(directOK, "expected the DM delete to sign")
	assert(
		testHexEqual(directSignature[:], KAT_DM_DELETE_SIGNATURE),
		"expected the DM delete vector",
	)
	assert(
		verifyDirectMessageDelete(direct, alice.publicKey, directSignature),
		"expected the DM delete to verify",
	)
	assert(
		!verifyRoomMessageDelete(direct, alice.publicKey, directSignature),
		"expected a DM delete not to verify as a room delete",
	)
	noOriginal := direct
	noOriginal.original = {}
	_, noOriginalOK := signDirectMessageDelete(noOriginal, alice.privateKey)
	assert(!noOriginalOK, "expected a delete without the message's ID not to sign")
}

// Generated by dev/tools/e2ee-vectors.py (sealed_edit_vector).
@(private = "file")
KAT_SEALED_EDIT_PLAINTEXT ::
	"a267636f6e74656e746f686920726f6f6d2c20656469746564687265706c6163657350a3e63f42d6" +
	"be6bb73209a728b2c99e1d"

// Protocol 30 (#76 M2): an edit's sealed plaintext carries "replaces" after "content", never
// "attachments", and may have empty content; new messages encode as before.
@(test)
testSealedEditPlaintext :: proc(t: ^testing.T) {
	_ = t
	label := testLabel("haychat-e2ee-test-room-plain-client-message-id")
	original: ClientMessageID
	copy(original[:], label[:CLIENT_MESSAGE_ID_SIZE])
	buffer: [DIRECT_MESSAGE_PLAINTEXT_MAX_SIZE]u8
	n, ok := encodeSealedMessagePlaintext("hi room, edited", nil, buffer[:], original)
	assert(ok, "expected the edit plaintext to encode")
	assert(testHexEqual(buffer[:n], KAT_SEALED_EDIT_PLAINTEXT), "expected the canonical vector")
	decoded, err := decodeSealedDirectMessagePlaintext(buffer[:n])
	defer SealedDirectMessagePlaintext_deinit(&decoded)
	assert(
		err == .None &&
		decoded.hasReplaces &&
		decoded.replaces == original &&
		decoded.content == "hi room, edited" &&
		len(decoded.attachments) == 0,
		fmt.tprintf("expected the edit back, got %v", err),
	)

	// A new message has no "replaces" and is byte for byte what it was before.
	n, ok = encodeSealedMessagePlaintext("hi room", nil, buffer[:])
	assert(ok && n == 1 + 8 + 1 + 7 && buffer[0] == 0xA1, "expected the A1 form of a message")
	plain, plainErr := decodeSealedDirectMessagePlaintext(buffer[:n])
	defer SealedDirectMessagePlaintext_deinit(&plain)
	assert(plainErr == .None && !plain.hasReplaces, "expected a new message to have no replaces")

	// An edit may be empty (its message's files stay), never with files or a zero original.
	n, ok = encodeSealedMessagePlaintext("", nil, buffer[:], original)
	assert(ok, "expected an empty edit to encode")
	empty, emptyErr := decodeSealedDirectMessagePlaintext(buffer[:n])
	defer SealedDirectMessagePlaintext_deinit(&empty)
	assert(emptyErr == .None && empty.hasReplaces && empty.content == "", "expected empty back")
	sealed := testSealedAttachments()
	_, ok = encodeSealedMessagePlaintext("x", sealed[:1], buffer[:], original)
	assert(!ok, "expected an edit with attachments to be refused")
	_, ok = encodeSealedMessagePlaintext("x", nil, buffer[:], ClientMessageID{})
	assert(!ok, "expected an edit of a zero ID to be refused")

	// The decoder refuses "replaces" of another length or type, a zero one, and one with files.
	n, ok = encodeSealedMessagePlaintext("a", nil, buffer[:], original)
	assert(ok, "expected a one-byte edit to encode")
	canonical := buffer[:n]
	// A2 "content" "a" "replaces" 50 <16>: the value head is at 1 + 8 + 2 + 9.
	head := 20
	assert(canonical[head] == 0x50, "expected the replaces head at its offset")
	refusals := make([dynamic][]u8, context.temp_allocator)
	mutate :: proc(source: []u8, offset: int, value: u8) -> []u8 {
		copied := make([]u8, len(source), context.temp_allocator)
		copy(copied, source)
		copied[offset] = value
		return copied
	}
	short := make([]u8, len(canonical) - 1, context.temp_allocator)
	copy(short, canonical[:len(canonical) - 1])
	short[head] = 0x4F
	append(&refusals, short)
	append(&refusals, mutate(canonical, head, 0x70))
	zero := make([]u8, len(canonical), context.temp_allocator)
	copy(zero, canonical)
	for &value in zero[head + 1:] {
		value = 0
	}
	append(&refusals, zero)
	long := make([]u8, len(canonical) + 1, context.temp_allocator)
	copy(long, canonical)
	long[head] = 0x51
	append(&refusals, long)
	for data, index in refusals {
		_, caseErr := decodeSealedDirectMessagePlaintext(data)
		assert(caseErr == .BadPlaintext, fmt.tprintf("expected refusal %d, got %v", index, caseErr))
	}
	Both :: struct {
		content:     string,
		replaces:    [16]u8,
		attachments: [1]struct {
			blobId: [16]u8,
			key:    [32]u8,
			sha256: [32]u8,
			size:   u64,
			name:   string,
			type:   string,
		},
	}
	both := Both {
		content = "x",
		replaces = original,
	}
	both.attachments[0] = {
		blobId = sealed[0].blobId,
		key    = transmute([32]u8)sealed[0].key,
		sha256 = sealed[0].sha256,
		size   = 9,
		name   = "a.txt",
		type   = "text/plain",
	}
	encoded, marshalErr := cbor.marshal(both)
	defer delete(encoded)
	assert(marshalErr == nil, "expected the plaintext with both to encode")
	_, err = decodeSealedDirectMessagePlaintext(encoded)
	assert(err == .BadPlaintext, "expected an edit with attachments to be refused")

	// A sealed DM edit opens with its original's ID.
	fields := testDirectMessageFields()
	alice := testUser("alice", TEST_ALICE_ID)
	aliceKeys := testEncryptionKeyPair("alice")
	bobKeys := testEncryptionKeyPair("bob")
	envelope: [SEALED_DIRECT_MESSAGE_ENVELOPE_MAX_BYTES]u8
	bobKEM := testKEMKey("bob")
	sealedLength, sealErr := sealDirectMessage(
		fields,
		"edited",
		{
			{fields.senderUserID, aliceKeys.publicKey, &testKEMKey("alice").encapsulation},
			{fields.recipientUserID, bobKeys.publicKey, &bobKEM.encapsulation},
		},
		alice.privateKey,
		envelope[:],
		nil,
		original,
	)
	assert(sealErr == .None, fmt.tprintf("expected the edit to seal, got %v", sealErr))
	opened, openErr := openDirectMessage(
		envelope[:sealedLength],
		fields,
		TEST_BOB_ID,
		bobKeys,
		ownKEMKey = &bobKEM.decapsulation,
	)
	defer SealedDirectMessagePlaintext_deinit(&opened)
	assert(
		openErr == .None && opened.hasReplaces && opened.replaces == original &&
		opened.content == "edited",
		fmt.tprintf("expected the sealed edit to open, got %v", openErr),
	)
}

// ---------------------------------------------------------------------------------------------
// Sealed envelopes, version 2 (protocol 40, post-quantum design 2, 5.1, 8).

TEST_V2_PLAINTEXT :: "a version 2 envelope's plaintext"

@(private = "file")
testV2AAD :: proc() -> RoomKeyAAD {
	fields := RoomKeyAADFields {
		serverIdentityPublicKey = testServerPublicKey(),
		roomID                  = TEST_ROOM_ID,
		epoch                   = 3,
		senderUserID            = TEST_ALICE_ID,
	}
	label := testLabel("haychat-e2ee-test-v2-chain")
	copy(fields.chainID[:], label[:CHAIN_ID_SIZE])
	return makeRoomKeyAAD(fields)
}

// Seals TEST_V2_PLAINTEXT from alice to alice, bob and carol into dst.
@(private = "file")
testSealV2Three :: proc(dst: []u8) -> []u8 {
	aad := testV2AAD()
	recipients := [3]EnvelopeRecipient {
		testRecipient("alice", TEST_ALICE_ID),
		testRecipient("bob", TEST_BOB_ID),
		testRecipient("carol", TEST_CAROL_ID),
	}
	n, err := sealEnvelopeV2(
		.SenderKey,
		aad[:],
		transmute([]u8)string(TEST_V2_PLAINTEXT),
		recipients[:],
		testUser("alice", TEST_ALICE_ID).privateKey,
		dst,
	)
	assert(err == .None, fmt.tprintf("expected a v2 envelope, got %v", err))
	return dst[:n]
}

// The core and the wrap for userID of a whole version 2 envelope.
@(private = "file")
testV2Split :: proc(data: []u8, userID: int) -> (core: []u8, wrap: []u8) {
	envelope, wraps, err := checkEnvelopeV2Structure(data)
	assert(err == .None, fmt.tprintf("expected a valid v2 envelope, got %v", err))
	index, found := SealedEnvelope_recipientIndex(envelope, userID)
	assert(found, fmt.tprintf("expected a wrap for %d", userID))
	return envelope.core, envelopeV2Wrap(wraps, index)
}

// Opens a core and a wrap as name (id) with the v2 test AAD; the error only.
@(private = "file")
testOpenV2As :: proc(
	core: []u8,
	wrap: []u8,
	name: string,
	id: int,
	withKEM := true,
	kind := EnvelopeKind.SenderKey,
) -> E2EEError {
	aad := testV2AAD()
	buffer: [SEALED_ENVELOPE_CIPHERTEXT_MAX_BYTES]u8
	kem: ^mlkem.Decapsulation_Key = withKEM ? &testKEMKey(name).decapsulation : nil
	plaintext, err := openEnvelopeV2(
		core,
		wrap,
		kind,
		aad[:],
		testUser("alice", TEST_ALICE_ID).publicKey,
		id,
		testEncryptionKeyPair(name),
		kem,
		buffer[:],
	)
	if err == .None {
		assert(string(plaintext) == TEST_V2_PLAINTEXT, "expected the v2 plaintext")
	}
	return err
}

// Offsets in a version 2 core and wrap (design 5.1).
TEST_V2_DIRECTORY_OFFSET :: SEALED_ENVELOPE_V2_HEADER_SIZE
TEST_V2_WRAP_KEM_OFFSET :: 8
TEST_V2_WRAP_KEY_OFFSET :: 8 + KEM_CIPHERTEXT_SIZE

@(test)
testEnvelopeV2RoundTripAndSplit :: proc(t: ^testing.T) {
	_ = t
	assert(ENVELOPE_V2_WRAP_SIZE == 1144, "expected 1144-byte wraps")
	assert(SEALED_ENVELOPE_V2_HEADER_SIZE == 37, "expected a 37-byte v2 header")
	assert(SEALED_ENVELOPE_V2_CORE_OVERHEAD == 145, "expected 145 bytes of v2 core overhead")
	assert(
		sealedEnvelopeV2CoreSize(ENCRYPTED_ROOM_MEMBERS_MAX, VOICE_KEY_PLAINTEXT_SIZE) <=
		SEALED_ENVELOPE_CORE_MAX_BYTES,
		"expected a 100-member core to fit",
	)
	assert(
		sealedEnvelopeV2Size(ENCRYPTED_ROOM_MEMBERS_MAX, VOICE_KEY_PLAINTEXT_SIZE) <=
		SEALED_ENVELOPE_MAX_BYTES,
		"expected a 100-member envelope to fit",
	)

	buffer := make([]u8, SEALED_ENVELOPE_MAX_BYTES, context.temp_allocator)
	data := testSealV2Three(buffer)
	assert(data[0] == 2 && data[2] == 1, "expected version 2 and ML-KEM-768")
	assert(
		len(data) == sealedEnvelopeV2Size(3, len(TEST_V2_PLAINTEXT)),
		fmt.tprintf("expected %d bytes, got %d", sealedEnvelopeV2Size(3, 32), len(data)),
	)
	envelope, wraps, err := checkEnvelopeV2Structure(data)
	assert(err == .None, fmt.tprintf("expected the structure check to pass, got %v", err))
	assert(envelope.wrapCount == 3 && len(wraps) == 3 * ENVELOPE_V2_WRAP_SIZE, "three wraps")
	assert(
		len(envelope.core) == sealedEnvelopeV2CoreSize(3, len(TEST_V2_PLAINTEXT)),
		"expected the core's size",
	)
	decoded, decodeErr := decodeSealedEnvelope(envelope.core)
	assert(decodeErr == .None && decoded.wrapCount == 3, "expected the core to decode alone")
	_, decodeErr = decodeSealedEnvelope(data)
	assert(decodeErr == .TrailingBytes, "expected decodeSealedEnvelope to take only a core")
	aad := testV2AAD()
	assert(
		verifySealedEnvelopeSignature(
			envelope,
			aad[:],
			testUser("alice", TEST_ALICE_ID).publicKey,
		) ==
		.None,
		"expected the core's signature to verify",
	)

	names := [3]string{"alice", "bob", "carol"}
	ids := [3]int{TEST_ALICE_ID, TEST_BOB_ID, TEST_CAROL_ID}
	for name, index in names {
		core, wrap := testV2Split(data, ids[index])
		assert(
			testOpenV2As(core, wrap, name, ids[index]) == .None,
			fmt.tprintf("expected %s to open the core and its wrap", name),
		)
		// openEnvelope takes the whole envelope or the core and a wrap too.
		plaintextBuffer: [SEALED_ENVELOPE_CIPHERTEXT_MAX_BYTES]u8
		kem := &testKEMKey(name).decapsulation
		plaintext, openErr := openEnvelope(
			data,
			.SenderKey,
			aad[:],
			testUser("alice", TEST_ALICE_ID).publicKey,
			ids[index],
			testEncryptionKeyPair(name),
			plaintextBuffer[:],
			ownKEMKey = kem,
		)
		assert(openErr == .None, fmt.tprintf("expected the whole envelope to open: %v", openErr))
		assert(string(plaintext) == TEST_V2_PLAINTEXT, "expected the plaintext")
		plaintext, openErr = openEnvelope(
			core,
			.SenderKey,
			aad[:],
			testUser("alice", TEST_ALICE_ID).publicKey,
			ids[index],
			testEncryptionKeyPair(name),
			plaintextBuffer[:],
			{wrap = wrap},
			kem,
		)
		assert(openErr == .None, fmt.tprintf("expected core + wrap to open: %v", openErr))
		assert(string(plaintext) == TEST_V2_PLAINTEXT, "expected the plaintext")
	}

	// One recipient, and 100 (the first and the last open).
	oneRecipient := [1]EnvelopeRecipient{testRecipient("bob", TEST_BOB_ID)}
	n: int
	n, err = sealEnvelopeV2(
		.SenderKey,
		aad[:],
		transmute([]u8)string(TEST_V2_PLAINTEXT),
		oneRecipient[:],
		testUser("alice", TEST_ALICE_ID).privateKey,
		buffer,
	)
	assert(err == .None && n == sealedEnvelopeV2Size(1, 32), "expected a one-wrap envelope")
	core, wrap := testV2Split(buffer[:n], TEST_BOB_ID)
	assert(testOpenV2As(core, wrap, "bob", TEST_BOB_ID) == .None, "expected one wrap to open")

	many := make([]EnvelopeRecipient, ENCRYPTED_ROOM_MEMBERS_MAX, context.temp_allocator)
	for &recipient, index in many {
		recipient = testRecipient(fmt.tprintf("member-%d", index), 100 + index)
	}
	n, err = sealEnvelopeV2(
		.SenderKey,
		aad[:],
		transmute([]u8)string(TEST_V2_PLAINTEXT),
		many,
		testUser("alice", TEST_ALICE_ID).privateKey,
		buffer,
	)
	assert(err == .None, fmt.tprintf("expected a 100-wrap envelope, got %v", err))
	for index in ([2]int{0, ENCRYPTED_ROOM_MEMBERS_MAX - 1}) {
		name := fmt.tprintf("member-%d", index)
		core, wrap = testV2Split(buffer[:n], 100 + index)
		assert(testOpenV2As(core, wrap, name, 100 + index) == .None, "expected member to open")
	}
	tooMany := make([]EnvelopeRecipient, SEALED_ENVELOPE_MAX_WRAPS + 1, context.temp_allocator)
	copy(tooMany, many)
	tooMany[SEALED_ENVELOPE_MAX_WRAPS] = testRecipient("bob", TEST_BOB_ID)
	_, err = sealEnvelopeV2(
		.SenderKey,
		aad[:],
		transmute([]u8)string(TEST_V2_PLAINTEXT),
		tooMany,
		testUser("alice", TEST_ALICE_ID).privateKey,
		buffer,
	)
	assert(err == .BadWrapCount, fmt.tprintf("expected BadWrapCount, got %v", err))
}

@(test)
testEnvelopeV2SealRefusals :: proc(t: ^testing.T) {
	_ = t
	aad := testV2AAD()
	buffer := make([]u8, SEALED_ENVELOPE_MAX_BYTES, context.temp_allocator)
	plaintext := transmute([]u8)string(TEST_V2_PLAINTEXT)
	signer := testUser("alice", TEST_ALICE_ID).privateKey
	seal :: proc(recipients: []EnvelopeRecipient, plaintext: []u8, dst: []u8) -> E2EEError {
		aad := testV2AAD()
		_, err := sealEnvelopeV2(
			.SenderKey,
			aad[:],
			plaintext,
			recipients,
			testUser("alice", TEST_ALICE_ID).privateKey,
			dst,
		)
		return err
	}
	bob := testRecipient("bob", TEST_BOB_ID)
	noKEM := bob
	noKEM.kemPublicKey = nil
	assert(seal({noKEM}, plaintext, buffer) == .MissingKEMKey, "expected MissingKEMKey")
	unset: mlkem.Encapsulation_Key
	badKEM := bob
	badKEM.kemPublicKey = &unset
	assert(seal({badKEM}, plaintext, buffer) == .BadRecipientKEMKey, "expected BadRecipientKEMKey")
	assert(seal({bob, bob}, plaintext, buffer) == .DuplicateRecipient, "expected a duplicate")
	zeroID := bob
	zeroID.userID = 0
	assert(seal({zeroID}, plaintext, buffer) == .BadRecipientUserID, "expected a bad user ID")
	assert(seal(nil, plaintext, buffer) == .NoRecipients, "expected NoRecipients")
	large := make([]u8, SEALED_ENVELOPE_CIPHERTEXT_MAX_BYTES, context.temp_allocator)
	assert(seal({bob}, large, buffer) == .PlaintextTooLarge, "expected PlaintextTooLarge")
	assert(
		seal({bob}, plaintext, buffer[:sealedEnvelopeV2Size(1, 32) - 1]) == .BufferTooSmall,
		"expected BufferTooSmall",
	)
	_, err := sealEnvelopeV2(EnvelopeKind(9), aad[:], plaintext, {bob}, signer, buffer)
	assert(err == .UnknownKind, fmt.tprintf("expected UnknownKind, got %v", err))
}

@(test)
testEnvelopeV2StructureCheck :: proc(t: ^testing.T) {
	_ = t
	buffer := make([]u8, SEALED_ENVELOPE_MAX_BYTES + 1, context.temp_allocator)
	data := testSealV2Three(buffer)
	copied := make([]u8, len(data) + 1, context.temp_allocator)
	check :: proc(copied: []u8, data: []u8, change: proc(data: []u8)) -> E2EEError {
		modified := copied[:len(data)]
		copy(modified, data)
		change(modified)
		_, _, err := checkEnvelopeV2Structure(modified)
		return err
	}
	_, _, err := checkEnvelopeV2Structure(data[:len(data) - 1])
	assert(err == .Truncated, fmt.tprintf("expected a short wrap Truncated, got %v", err))
	copy(copied, data)
	copied[len(data)] = 0
	_, _, err = checkEnvelopeV2Structure(copied[:len(data) + 1])
	assert(err == .TrailingBytes, fmt.tprintf("expected TrailingBytes, got %v", err))
	coreLength := sealedEnvelopeV2CoreSize(3, len(TEST_V2_PLAINTEXT))
	_, _, err = checkEnvelopeV2Structure(data[:coreLength])
	assert(err == .Truncated, fmt.tprintf("expected a core alone Truncated, got %v", err))
	_, _, err = checkEnvelopeV2Structure(buffer[:SEALED_ENVELOPE_MAX_BYTES + 1])
	assert(err == .TooLarge, fmt.tprintf("expected TooLarge, got %v", err))

	// Every wrap's user ID and digest against the directory.
	assert(check(copied, data, proc(data: []u8) {
			coreLength := sealedEnvelopeV2CoreSize(3, len(TEST_V2_PLAINTEXT))
			first := data[coreLength:][:ENVELOPE_V2_WRAP_SIZE]
			second := data[coreLength + ENVELOPE_V2_WRAP_SIZE:][:ENVELOPE_V2_WRAP_SIZE]
			swap: [ENVELOPE_V2_WRAP_SIZE]u8
			copy(swap[:], first)
			copy(first, second)
			copy(second, swap[:])
		}) == .WrongWrapRecipient, "expected swapped wraps refused")
	assert(check(copied, data, proc(data: []u8) {
			coreLength := sealedEnvelopeV2CoreSize(3, len(TEST_V2_PLAINTEXT))
			data[coreLength + ENVELOPE_V2_WRAP_SIZE + TEST_V2_WRAP_KEM_OFFSET + 5] ~= 1
		}) == .BadWrapDigest, "expected a changed ML-KEM ciphertext refused")
	assert(check(copied, data, proc(data: []u8) {data[len(data) - 1] ~= 1}) == .BadWrapDigest,
		"expected a changed wrapped key refused")
	assert(check(copied, data, proc(data: []u8) {
			data[TEST_V2_DIRECTORY_OFFSET + 8 + 3] ~= 1
		}) == .BadWrapDigest, "expected a changed directory digest refused")
	assert(check(copied, data, proc(data: []u8) {
			data[TEST_V2_DIRECTORY_OFFSET] = TEST_DAVE_ID
		}) == .WrongWrapRecipient, "expected a changed directory user ID refused")
	assert(check(copied, data, proc(data: []u8) {
			data[TEST_V2_DIRECTORY_OFFSET + ENVELOPE_V2_DIRECTORY_ENTRY_SIZE] = TEST_ALICE_ID
		}) == .DuplicateRecipient, "expected a duplicate directory entry refused")
	assert(check(copied, data, proc(data: []u8) {data[2] = 2}) == .UnsupportedKEMAlgorithm,
		"expected an unknown KEM algorithm refused")
	assert(check(copied, data, proc(data: []u8) {data[1] = 0}) == .UnknownKind,
		"expected an unknown kind refused")
	assert(check(copied, data, proc(data: []u8) {data[35] = 0}) == .BadWrapCount,
		"expected zero wraps refused")
	assert(check(copied, data, proc(data: []u8) {data[36] = 2}) == .BadWrapCount,
		"expected 514 wraps refused")
	assert(check(copied, data, proc(data: []u8) {data[0] = 4}) == .UnsupportedVersion,
		"expected version 4 refused")

	// A version 1 envelope is not a version 2 one, and the server takes no version 1 upload.
	vectorBuffer: [SEALED_ENVELOPE_V1_MAX_BYTES]u8
	vector := testSealVectorDirectMessage(vectorBuffer[:])
	_, _, err = checkEnvelopeV2Structure(vector)
	assert(err == .UnsupportedVersion, fmt.tprintf("expected v1 UnsupportedVersion, got %v", err))
}

// A sender re-signs its own core after a change (testResign with the version 2 domain), so the
// layers under the signature are reached.
@(private = "file")
testResignV2Core :: proc(data: []u8) {
	aad := testV2AAD()
	testResign(
		data[:sealedEnvelopeV2CoreSize(3, len(TEST_V2_PLAINTEXT))],
		ENVELOPE_V2_SIGNATURE_DOMAIN,
		aad[:],
		testUser("alice", TEST_ALICE_ID).privateKey,
	)
}

// Points directory entry index at wrap's digest (the sender re-signs after).
@(private = "file")
testV2SetDigest :: proc(data: []u8, index: int, wrap: []u8) {
	digest := envelopeV2WrapDigest(wrap)
	copy(data[TEST_V2_DIRECTORY_OFFSET + index * ENVELOPE_V2_DIRECTORY_ENTRY_SIZE + 8:], digest[:])
}

@(test)
testEnvelopeV2OpenRefusals :: proc(t: ^testing.T) {
	_ = t
	buffer := make([]u8, SEALED_ENVELOPE_MAX_BYTES, context.temp_allocator)
	data := testSealV2Three(buffer)
	core, bobWrap := testV2Split(data, TEST_BOB_ID)
	_, carolWrap := testV2Split(data, TEST_CAROL_ID)
	_, aliceWrap := testV2Split(data, TEST_ALICE_ID)
	modified := make([]u8, len(data), context.temp_allocator)
	reset :: proc(modified, data: []u8) -> (core: []u8, wraps: []u8) {
		copy(modified, data)
		coreLength := sealedEnvelopeV2CoreSize(3, len(TEST_V2_PLAINTEXT))
		return modified[:coreLength], modified[coreLength:]
	}

	assert(testOpenV2As(core, bobWrap, "bob", TEST_BOB_ID) == .None, "expected bob to open")
	assert(
		testOpenV2As(core, bobWrap, "bob", TEST_BOB_ID, withKEM = false) == .MissingKEMKey,
		"expected MissingKEMKey without an ML-KEM key",
	)
	assert(
		testOpenV2As(core, bobWrap, "carol", TEST_BOB_ID) == .BadWrap,
		"expected another account's keys to fail the wrap",
	)
	assert(
		testOpenV2As(core, carolWrap, "bob", TEST_BOB_ID) == .BadWrapDigest,
		"expected another recipient's wrap refused by its digest",
	)
	assert(
		testOpenV2As(core, bobWrap[:ENVELOPE_V2_WRAP_SIZE - 1], "bob", TEST_BOB_ID) ==
		.BadWrapSize,
		"expected a short wrap refused",
	)
	assert(
		testOpenV2As(core, nil, "bob", TEST_BOB_ID) == .BadWrapSize,
		"expected a core without a wrap refused",
	)
	assert(
		testOpenV2As(core, bobWrap, "dave", TEST_DAVE_ID) == .NoWrapForRecipient,
		"expected NoWrapForRecipient for an account not in the directory",
	)
	assert(
		testOpenV2As(core, bobWrap, "bob", TEST_BOB_ID, kind = .VoiceKey) == .WrongKind,
		"expected WrongKind",
	)
	assert(
		testOpenV2As(core[:len(core) - 1], bobWrap, "bob", TEST_BOB_ID) == .Truncated,
		"expected a truncated core refused",
	)
	extended := make([]u8, len(core) + 1, context.temp_allocator)
	copy(extended, core)
	assert(
		testOpenV2As(extended, bobWrap, "bob", TEST_BOB_ID) == .TrailingBytes,
		"expected a core with trailing bytes refused with a wrap",
	)

	// Every byte of the core is covered by the signature (or refused before it).
	for offset in 0 ..< len(core) {
		changedCore, _ := reset(modified, data)
		changedCore[offset] ~= 0x01
		err := testOpenV2As(changedCore, bobWrap, "bob", TEST_BOB_ID)
		assert(err != .None, fmt.tprintf("expected a change at core byte %d refused", offset))
	}
	// Every 7th byte of the wrap is covered by the directory digest.
	for offset := 0; offset < ENVELOPE_V2_WRAP_SIZE; offset += 7 {
		changedWrap: [ENVELOPE_V2_WRAP_SIZE]u8
		copy(changedWrap[:], bobWrap)
		changedWrap[offset] ~= 0x01
		err := testOpenV2As(core, changedWrap[:], "bob", TEST_BOB_ID)
		assert(
			err == .BadWrapDigest,
			fmt.tprintf("expected a change at wrap byte %d refused, got %v", offset, err),
		)
	}

	// Wrong sender key and a different AAD fail the signature.
	{
		aad := testV2AAD()
		aad[len(aad) - 1] ~= 1
		plaintextBuffer: [SEALED_ENVELOPE_CIPHERTEXT_MAX_BYTES]u8
		_, err := openEnvelopeV2(
			core,
			bobWrap,
			.SenderKey,
			aad[:],
			testUser("alice", TEST_ALICE_ID).publicKey,
			TEST_BOB_ID,
			testEncryptionKeyPair("bob"),
			&testKEMKey("bob").decapsulation,
			plaintextBuffer[:],
		)
		assert(err == .BadSignature, fmt.tprintf("expected a changed AAD refused, got %v", err))
		aad = testV2AAD()
		_, err = openEnvelopeV2(
			core,
			bobWrap,
			.SenderKey,
			aad[:],
			testUser("mallory", 99).publicKey,
			TEST_BOB_ID,
			testEncryptionKeyPair("bob"),
			&testKEMKey("bob").decapsulation,
			plaintextBuffer[:],
		)
		assert(err == .BadSignature, fmt.tprintf("expected another signer refused, got %v", err))
	}

	// Below the signature, as a sender who tampers with its own envelope could.
	{
		// A directory entry naming bob that points at carol's wrap.
		changedCore, _ := reset(modified, data)
		testV2SetDigest(changedCore, 1, carolWrap)
		testResignV2Core(modified)
		err := testOpenV2As(changedCore, carolWrap, "bob", TEST_BOB_ID)
		assert(err == .WrongWrapRecipient, fmt.tprintf("expected WrongWrapRecipient, got %v", err))
	}
	{
		// A changed ML-KEM ciphertext, its digest fixed: implicit rejection fails the wrap.
		changedCore, wraps := reset(modified, data)
		wrap := envelopeV2Wrap(wraps, 1)
		wrap[TEST_V2_WRAP_KEM_OFFSET + 100] ~= 0x01
		testV2SetDigest(changedCore, 1, wrap)
		testResignV2Core(modified)
		err := testOpenV2As(changedCore, wrap, "bob", TEST_BOB_ID)
		assert(err == .BadWrap, fmt.tprintf("expected a changed ML-KEM ciphertext, got %v", err))
		// The other recipients still open theirs.
		assert(
			testOpenV2As(changedCore, envelopeV2Wrap(wraps, 2), "carol", TEST_CAROL_ID) == .None,
			"expected carol's wrap untouched",
		)
	}
	{
		// A changed wrapped key, its digest fixed.
		changedCore, wraps := reset(modified, data)
		wrap := envelopeV2Wrap(wraps, 1)
		wrap[TEST_V2_WRAP_KEY_OFFSET] ~= 0x01
		testV2SetDigest(changedCore, 1, wrap)
		testResignV2Core(modified)
		err := testOpenV2As(changedCore, wrap, "bob", TEST_BOB_ID)
		assert(err == .BadWrap, fmt.tprintf("expected a changed wrapped key, got %v", err))
	}
	{
		// Alice's wrap given to bob with bob's ID written in it and the digest fixed: the wrap
		// key binds the recipient's keys, so it does not open.
		changedCore, wraps := reset(modified, data)
		wrap := envelopeV2Wrap(wraps, 1)
		copy(wrap, aliceWrap)
		endian.unchecked_put_u64le(wrap[:8], u64(TEST_BOB_ID))
		testV2SetDigest(changedCore, 1, wrap)
		testResignV2Core(modified)
		err := testOpenV2As(changedCore, wrap, "bob", TEST_BOB_ID)
		assert(err == .BadWrap, fmt.tprintf("expected another's wrap to fail, got %v", err))
	}
	{
		// An all-zero ephemeral X25519 key.
		changedCore, _ := reset(modified, data)
		for index in 3 ..< 3 + ENCRYPTION_PUBLIC_KEY_SIZE {
			changedCore[index] = 0
		}
		testResignV2Core(modified)
		err := testOpenV2As(changedCore, bobWrap, "bob", TEST_BOB_ID)
		assert(err == .BadEphemeralKey, fmt.tprintf("expected BadEphemeralKey, got %v", err))
	}
	{
		// A changed body.
		changedCore, _ := reset(modified, data)
		changedCore[len(changedCore) - AUTH_SIGNATURE_SIZE - 1] ~= 0x01
		testResignV2Core(modified)
		err := testOpenV2As(changedCore, bobWrap, "bob", TEST_BOB_ID)
		assert(err == .BadCiphertext, fmt.tprintf("expected BadCiphertext, got %v", err))
	}
	{
		// A version 1 signature domain over a version 2 core fails.
		changedCore, _ := reset(modified, data)
		aad := testV2AAD()
		testResign(
			changedCore,
			ENVELOPE_SIGNATURE_DOMAIN,
			aad[:],
			testUser("alice", TEST_ALICE_ID).privateKey,
		)
		err := testOpenV2As(changedCore, bobWrap, "bob", TEST_BOB_ID)
		assert(err == .BadSignature, fmt.tprintf("expected the v1 domain refused, got %v", err))
	}

	// openEnvelopeV2 refuses a version 1 envelope; openEnvelope still opens it.
	vectorBuffer: [SEALED_ENVELOPE_V1_MAX_BYTES]u8
	vector := testSealVectorDirectMessage(vectorBuffer[:])
	assert(
		testOpenV2As(vector, nil, "bob", TEST_BOB_ID) == .UnsupportedVersion,
		"expected openEnvelopeV2 to refuse version 1",
	)
	assert(
		testOpenAsBob(vector, testDirectMessageFields()) == .None,
		"expected a version 1 envelope to keep opening",
	)
}

// The KAT_DM_V2_ENVELOPE vector: alice's direct message to bob as a version 2 envelope, every
// random input (message key, ephemeral key, nonce, each ML-KEM encapsulation) from a label.
@(private = "file")
testSealVectorDirectMessageV2 :: proc(dst: []u8) -> []u8 {
	fields := testDirectMessageFields()
	aad := makeDirectMessageAAD(fields)
	plaintext: [DIRECT_MESSAGE_PLAINTEXT_MAX_SIZE]u8
	plaintextLength, encodeOK := encodeSealedDirectMessagePlaintext("hello, bob", plaintext[:])
	assert(encodeOK, "expected the vector plaintext to encode")
	recipients := [2]EnvelopeRecipient {
		testRecipient("alice", TEST_ALICE_ID),
		testRecipient("bob", TEST_BOB_ID),
	}
	randomness: EnvelopeV2Randomness
	defer EnvelopeV2Randomness_wipe(&randomness)
	randomness.messageKey = MessageKey(testLabel("haychat-e2ee-test-dm-v2-message-key"))
	randomness.ephemeralPrivateKey = EncryptionPrivateKeyBytes(
		testLabel("haychat-e2ee-test-dm-v2-ephemeral"),
	)
	nonceLabel := testLabel("haychat-e2ee-test-dm-v2-nonce")
	copy(randomness.nonce[:], nonceLabel[:E2EE_NONCE_SIZE])
	for index in 0 ..< 2 {
		randomness.kem[index] = KEMEncapsulationRandomness(
			testLabel(fmt.tprintf("haychat-e2ee-test-dm-v2-kem-%d", index)),
		)
	}
	n, err := sealEnvelopeV2WithRandomness(
		.DirectMessage,
		aad[:],
		plaintext[:plaintextLength],
		recipients[:],
		testUser("alice", TEST_ALICE_ID).privateKey,
		&randomness,
		dst,
	)
	assert(err == .None, fmt.tprintf("expected the v2 vector envelope to seal, got %v", err))
	return dst[:n]
}

@(test)
testDirectMessageEnvelopeV2Vector :: proc(t: ^testing.T) {
	_ = t
	// The ML-KEM-768 key from bob's seed is FIPS 203's (dev/tools/e2ee-vectors.py checks its
	// ML-KEM against NIST ACVP vectors).
	bobKEM := testKEMKey("bob")
	digest := kemPublicKeyDigest(bobKEM.publicKey)
	assert(testHexEqual(digest[:], KAT_KEM_PUBLIC_BOB_SHA256), "expected bob's ML-KEM key")

	buffer: [SEALED_DIRECT_MESSAGE_ENVELOPE_MAX_BYTES]u8
	data := testSealVectorDirectMessageV2(buffer[:])
	expectedBuffer: [SEALED_DIRECT_MESSAGE_ENVELOPE_MAX_BYTES]u8
	expected := testHex(KAT_DM_V2_ENVELOPE, expectedBuffer[:])
	assert(
		len(data) == len(expected) && string(data) == string(expected),
		fmt.tprintf("expected the v2 envelope vector byte for byte (%d bytes, got %d)",
			len(expected), len(data)),
	)

	// Bob's wrap key from his side: ML-KEM decapsulation of his wrap and X25519.
	envelope, wraps, err := checkEnvelopeV2Structure(data)
	assert(err == .None, fmt.tprintf("expected the vector's structure to pass, got %v", err))
	bobWrap := envelopeV2Wrap(wraps, 1)
	kemSecret: [KEM_SHARED_SECRET_SIZE]u8
	kemCiphertext := bobWrap[TEST_V2_WRAP_KEM_OFFSET:TEST_V2_WRAP_KEY_OFFSET]
	_mlkem.kem_decaps_internal(kemSecret[:], &bobKEM.decapsulation, kemCiphertext)
	bobKeys := testEncryptionKeyPair("bob")
	x25519Secret: [ENCRYPTION_PUBLIC_KEY_SIZE]u8
	x25519.scalarmult(x25519Secret[:], bobKeys.privateKey[:], envelope.ephemeralKey[:])
	aad := makeDirectMessageAAD(testDirectMessageFields())
	wrapKey := deriveEnvelopeWrapKeyV2(
		kemSecret,
		x25519Secret,
		envelope.ephemeralKey,
		bobKeys.publicKey,
		.DirectMessage,
		kemCiphertext,
		digest,
		aad[:],
	)
	assert(testHexEqual(wrapKey[:], KAT_DM_V2_WRAP_KEY_BOB), "expected bob's v2 wrap key")

	opened, openErr := openDirectMessage(
		data,
		testDirectMessageFields(),
		TEST_BOB_ID,
		bobKeys,
		ownKEMKey = &bobKEM.decapsulation,
	)
	assert(openErr == .None, fmt.tprintf("expected bob to open the vector, got %v", openErr))
	defer SealedDirectMessagePlaintext_deinit(&opened)
	assert(opened.content == "hello, bob", "expected the vector's content")
	assert(
		verifyDirectMessageEnvelope(data, testDirectMessageFields()) == .None,
		"expected the server's check to pass on the vector",
	)
}

// A direct message as evidence (protocol 48, #267), against the envelope vectors: the message
// key a recipient takes out of an envelope is the one the script sealed with, and the evidence
// opens with it without either side's own keys. The evidence of versions 2 and 3 is the core.
@(test)
testDirectMessageEvidenceVectors :: proc(t: ^testing.T) {
	_ = t
	fields := testDirectMessageFields()
	bobKeys := testEncryptionKeyPair("bob")
	bobKEM := testKEMKey("bob")
	Vector :: struct {
		hexValue: string,
		label:    string,
		size:     int, // the evidence's, of the vector's bytes
	}
	vectors := [3]Vector {
		{KAT_DM_ENVELOPE, "haychat-e2ee-test-dm-message-key", len(KAT_DM_ENVELOPE) / 2},
		{
			KAT_DM_V2_ENVELOPE,
			"haychat-e2ee-test-dm-v2-message-key",
			len(KAT_DM_V2_ENVELOPE) / 2 - 2 * ENVELOPE_V2_WRAP_SIZE,
		},
		{
			KAT_DM_V3_ENVELOPE,
			"haychat-e2ee-test-dm-v3-message-key",
			len(KAT_DM_V3_ENVELOPE) / 2 - 2 * ENVELOPE_V3_WRAP_SIZE,
		},
	}
	for vector, index in vectors {
		buffer: [SEALED_DIRECT_MESSAGE_ENVELOPE_MAX_BYTES]u8
		data := testHex(vector.hexValue, buffer[:])
		disclosed: MessageKey
		opened, openErr := openDirectMessage(
			data,
			fields,
			TEST_BOB_ID,
			bobKeys,
			ownKEMKey = &bobKEM.decapsulation,
			disclosedKey = &disclosed,
		)
		SealedDirectMessagePlaintext_deinit(&opened)
		assert(openErr == .None, fmt.tprintf("vector %d: %v", index, openErr))
		assert(
			disclosed == MessageKey(testLabel(vector.label)),
			fmt.tprintf("vector %d: expected the script's message key", index),
		)

		evidence, ok := directMessageEvidence(data)
		assert(
			ok && len(evidence) == vector.size,
			fmt.tprintf("vector %d: evidence of %d bytes", index, len(evidence)),
		)
		assert(
			verifyDirectMessageEvidence(evidence, fields) == .None,
			fmt.tprintf("vector %d: expected the signature check without a key", index),
		)
		read, readErr := openDirectMessageEvidence(evidence, fields, disclosed)
		defer SealedDirectMessagePlaintext_deinit(&read)
		assert(readErr == .None, fmt.tprintf("vector %d: %v", index, readErr))
		assert(read.content == "hello, bob", fmt.tprintf("vector %d: %q", index, read.content))

		// Another key: version 3 says so before the body is touched, the others by the body.
		wrong := disclosed
		wrong[31] ~= 1
		_, wrongErr := openDirectMessageEvidence(evidence, fields, wrong)
		wanted: E2EEError =
			evidence[0] == SEALED_ENVELOPE_V3_VERSION ? .BadKeyCommitment : .BadCiphertext
		assert(wrongErr == wanted, fmt.tprintf("vector %d, wrong key: %v", index, wrongErr))
		// The evidence is the signed part and nothing after it.
		if len(evidence) < len(data) {
			assert(
				verifyDirectMessageEvidence(data, fields) == .TrailingBytes &&
				verifyDirectMessageEvidence(data[:len(evidence) + 1], fields) == .TrailingBytes,
				fmt.tprintf("vector %d: expected wraps to be no evidence", index),
			)
		}
	}
}

// A version 3 core does not name its recipients, so as evidence it is held to what its signature
// covers: both accounts, both identity keys and the message ID. Asking a core for its recipients
// is a programming error (SealedEnvelope_recipientUserID), which no evidence may reach.
@(test)
testDirectMessageEvidenceVersion3Core :: proc(t: ^testing.T) {
	_ = t
	fields := testDirectMessageFields()
	buffer: [SEALED_DIRECT_MESSAGE_ENVELOPE_MAX_BYTES]u8
	data := testHex(KAT_DM_V3_ENVELOPE, buffer[:])
	core, ok := directMessageEvidence(data)
	assert(ok, "expected evidence")
	assert(verifyDirectMessageEvidence(core, fields) == .None, "expected the core to verify")

	Case :: struct {
		change: proc(fields: ^DirectMessageAADFields),
		what:   string,
	}
	cases := [?]Case {
		{proc(fields: ^DirectMessageAADFields) {fields.recipientUserID += 1}, "the recipient"},
		{proc(fields: ^DirectMessageAADFields) {fields.senderUserID += 1}, "the sender"},
		{
			proc(fields: ^DirectMessageAADFields) {fields.recipientIdentityPublicKey[0] ~= 1},
			"the recipient's identity key",
		},
		{proc(fields: ^DirectMessageAADFields) {fields.clientMessageID[0] ~= 1}, "the ID"},
		{
			proc(fields: ^DirectMessageAADFields) {fields.serverIdentityPublicKey[0] ~= 1},
			"the server",
		},
	}
	for test in cases {
		changed := fields
		test.change(&changed)
		assert(
			verifyDirectMessageEvidence(core, changed) == .BadSignature,
			fmt.tprintf("expected %s to be signed", test.what),
		)
	}

	// Nobody writes to themselves: signed by alice, but no direct message.
	toSelf := fields
	toSelf.recipientUserID = toSelf.senderUserID
	toSelf.recipientIdentityPublicKey = toSelf.senderIdentityPublicKey
	aad := makeDirectMessageAAD(toSelf)
	sealed: [SEALED_ENVELOPE_CORE_MAX_BYTES]u8
	n, err := sealEnvelopeV3(
		.DirectMessage,
		aad[:],
		transmute([]u8)string("a note"),
		{testRecipient("alice", TEST_ALICE_ID)},
		testUser("alice", TEST_ALICE_ID).privateKey,
		sealed[:],
	)
	assert(err == .None, fmt.tprintf("expected the note to seal, got %v", err))
	core, ok = directMessageEvidence(sealed[:n])
	assert(ok && verifyDirectMessageEvidence(core, toSelf) == .WrongRecipients, "to alice herself")
}

// Evidence of version 1 and 2 still says whom it was wrapped for, and that must be the two sides:
// an envelope that alice signed, but wrapped for others, is no message of this conversation.
@(test)
testDirectMessageEvidenceOldWraps :: proc(t: ^testing.T) {
	_ = t
	fields := testDirectMessageFields()
	aad := makeDirectMessageAAD(fields)
	alice := testRecipient("alice", TEST_ALICE_ID)
	bob := testRecipient("bob", TEST_BOB_ID)
	carol := testRecipient("carol", TEST_CAROL_ID)
	Case :: struct {
		recipients: []EnvelopeRecipient,
		err:        E2EEError,
	}
	cases := [?]Case {
		{{alice, bob}, .None},
		{{alice}, .WrongRecipients},
		{{bob}, .WrongRecipients},
		{{alice, carol}, .WrongRecipients},
		{{bob, carol}, .WrongRecipients},
		{{alice, bob, carol}, .WrongRecipients},
	}
	for version in 1 ..= 2 {
		seal := version == 1 ? sealEnvelope : sealEnvelopeV2
		for test, index in cases {
			buffer: [SEALED_DIRECT_MESSAGE_ENVELOPE_MAX_BYTES]u8
			n, sealErr := seal(
				.DirectMessage,
				aad[:],
				transmute([]u8)string("to whom?"),
				test.recipients,
				testUser("alice", TEST_ALICE_ID).privateKey,
				buffer[:],
			)
			assert(sealErr == .None, fmt.tprintf("version %d: %v", version, sealErr))
			evidence, ok := directMessageEvidence(buffer[:n])
			err := verifyDirectMessageEvidence(evidence, fields)
			assert(
				ok && err == test.err,
				fmt.tprintf("version %d, case %d: got %v, not %v", version, index, err, test.err),
			)
		}
	}
}

// ── Envelope version 3 (protocol 49, forward secrecy design 7.1) ──

TEST_V3_PLAINTEXT :: TEST_V2_PLAINTEXT

// The name of name's key.
@(private = "file")
testKeyID :: proc(name: string) -> EncryptionKeyID {
	return encryptionKeyID(
		testEncryptionKeyPair(name).publicKey,
		kemPublicKeyDigest(testKEMKey(name).publicKey),
	)
}

@(test)
testEncryptionKeyIDVector :: proc(t: ^testing.T) {
	_ = t
	alice, bob := testKeyID("alice"), testKeyID("bob")
	assert(testHexEqual(alice[:], KAT_KEY_ID_ALICE), fmt.tprintf("expected alice's ID: %x", alice))
	assert(testHexEqual(bob[:], KAT_KEY_ID_BOB), fmt.tprintf("expected bob's ID: %x", bob))

	// Each half of the key changes it.
	encryptionKey := testEncryptionKeyPair("alice").publicKey
	digest := kemPublicKeyDigest(testKEMKey("alice").publicKey)
	changedKey := encryptionKey
	changedKey[31] ~= 1
	assert(encryptionKeyID(changedKey, digest) != alice, "expected the X25519 key to count")
	changedDigest := digest
	changedDigest[31] ~= 1
	assert(
		encryptionKeyID(encryptionKey, changedDigest) != alice,
		"expected the ML-KEM key to count",
	)
}

// The leaf hashes of the vector's first count entries (dev/tools/e2ee-vectors.py, tree_vectors):
// 1152 bytes each, a label's hash 36 times.
@(private = "file")
testTreeLeaves :: proc(count: int) -> []u8 {
	wraps := make([]u8, count * ENVELOPE_V3_WRAP_SIZE, context.temp_allocator)
	for index in 0 ..< count {
		label := testLabel(fmt.tprintf("haychat-e2ee-test-tree-%d", index))
		wrap := envelopeV3Wrap(wraps, index)
		for offset := 0; offset < len(wrap); offset += len(label) {
			copy(wrap[offset:], label[:])
		}
	}
	leaves := make([]u8, count * ENVELOPE_TREE_HASH_SIZE, context.temp_allocator)
	envelopeV3LeafHashes(wraps, leaves)
	return leaves
}

@(private = "file")
testTreeLeaf :: proc(leaves: []u8, index: int) -> EnvelopeTreeHash {
	leaf: EnvelopeTreeHash
	copy(leaf[:], leaves[index * ENVELOPE_TREE_HASH_SIZE:])
	return leaf
}

@(test)
testEnvelopeTreeVectors :: proc(t: ^testing.T) {
	_ = t
	leaves := testTreeLeaves(SEALED_ENVELOPE_MAX_WRAPS)
	tree := new(EnvelopeTree, context.temp_allocator)
	roots := [?]struct {
		count: int,
		hex:   string,
	} {
		{1, KAT_TREE_ROOT_1},
		{2, KAT_TREE_ROOT_2},
		{3, KAT_TREE_ROOT_3},
		{500, KAT_TREE_ROOT_500},
		{100, KAT_TREE_ROOT_100},
	}
	for expected in roots {
		assert(
			EnvelopeTree_build(tree, leaves[:expected.count * ENVELOPE_TREE_HASH_SIZE]),
			"expected a tree",
		)
		root := EnvelopeTree_root(tree)
		assert(
			testHexEqual(root[:], expected.hex),
			fmt.tprintf("expected the root over %d, got %x", expected.count, root),
		)
	}
	buffer: [ENVELOPE_V3_PATH_MAX_BYTES]u8
	path := EnvelopeTree_path(tree, 68, &buffer)
	assert(testHexEqual(path, KAT_TREE_PATH_100_68), "expected the path of leaf 68 of 100")
	assert(EnvelopeTree_build(tree, leaves), "expected a tree over 500")
	path = EnvelopeTree_path(tree, 257, &buffer)
	assert(testHexEqual(path, KAT_TREE_PATH_500_257), "expected the path of leaf 257 of 500")

	// Every root and path of 1 to 100 leaves, as the RFC's recursive definition gives them.
	hash: sha2.Context_256
	sha2.init_256(&hash)
	for count in 1 ..= 100 {
		built := EnvelopeTree_build(tree, leaves[:count * ENVELOPE_TREE_HASH_SIZE])
		assert(built, "expected a tree")
		root := EnvelopeTree_root(tree)
		sha2.update(&hash, root[:])
		for position in 0 ..< count {
			sha2.update(&hash, EnvelopeTree_path(tree, position, &buffer))
		}
	}
	all: [32]u8
	sha2.final(&hash, all[:])
	assert(testHexEqual(all[:], KAT_TREE_ALL_SHA256), fmt.tprintf("expected all paths: %x", all))
}

@(test)
testEnvelopeTreePaths :: proc(t: ^testing.T) {
	_ = t
	leaves := testTreeLeaves(SEALED_ENVELOPE_MAX_WRAPS)
	tree := new(EnvelopeTree, context.temp_allocator)
	buffer: [ENVELOPE_V3_PATH_MAX_BYTES]u8
	longer: [ENVELOPE_V3_PATH_MAX_BYTES + ENVELOPE_TREE_HASH_SIZE]u8
	leads :: proc(
		leaf: EnvelopeTreeHash,
		position, count: int,
		path: []u8,
		root: EnvelopeTreeHash,
	) -> bool {
		reached, ok := envelopeTreePathRoot(leaf, position, count, path)
		return ok && reached == root
	}
	// Every tree up to a full room with one device each, and some of the larger ones.
	larger := [?]int{127, 128, 129, 256, 257, SEALED_ENVELOPE_MAX_WRAPS}
	for tree_ in 1 ..= 100 + len(larger) {
		count := tree_ <= 100 ? tree_ : larger[tree_ - 101]
		built := EnvelopeTree_build(tree, leaves[:count * ENVELOPE_TREE_HASH_SIZE])
		assert(built, "expected a tree")
		root := EnvelopeTree_root(tree)
		for position := 0; position < count; position += count <= 100 ? 1 : 61 {
			leaf := testTreeLeaf(leaves, position)
			path := EnvelopeTree_path(tree, position, &buffer)
			name := fmt.tprintf("leaf %d of %d", position, count)
			assert(leads(leaf, position, count, path, root), fmt.tprintf("%s: right path", name))
			changed := leaf
			changed[position % 32] ~= 1
			assert(!leads(changed, position, count, path, root), fmt.tprintf("%s: leaf", name))
			for other in 0 ..< count {
				assert(
					other == position || !leads(leaf, other, count, path, root),
					fmt.tprintf("%s: position %d accepted", name, other),
				)
			}
			assert(
				!leads(leaf, -1, count, path, root) && !leads(leaf, count, count, path, root),
				fmt.tprintf("%s: a position outside the tree", name),
			)
			// One hash more or less, a part of one, and a changed one.
			copy(longer[:], path)
			extended := longer[:len(path) + ENVELOPE_TREE_HASH_SIZE]
			assert(
				!leads(leaf, position, count, extended, root),
				fmt.tprintf("%s: long path", name),
			)
			assert(
				!leads(leaf, position, count, longer[:len(path) + 1], root),
				fmt.tprintf("%s: path with one byte more", name),
			)
			if len(path) == 0 {
				continue
			}
			short := path[:len(path) - ENVELOPE_TREE_HASH_SIZE]
			assert(!leads(leaf, position, count, short, root), fmt.tprintf("%s: short path", name))
			for hash := 0; hash < len(path); hash += ENVELOPE_TREE_HASH_SIZE {
				longer[hash + position % 32] ~= 1
				assert(
					!leads(leaf, position, count, longer[:len(path)], root),
					fmt.tprintf("%s: changed hash %d", name, hash / ENVELOPE_TREE_HASH_SIZE),
				)
				longer[hash + position % 32] ~= 1
			}
		}
		assert(EnvelopeTree_path(tree, count, &buffer) == nil, "expected no path past the leaves")
		assert(EnvelopeTree_path(tree, -1, &buffer) == nil, "expected no path before them")
	}
	assert(!EnvelopeTree_build(tree, nil), "expected no tree over nothing")
	assert(!EnvelopeTree_build(tree, leaves[:33]), "expected no tree over a part of a hash")
	tooMany := make([]u8, len(leaves) + ENVELOPE_TREE_HASH_SIZE, context.temp_allocator)
	assert(!EnvelopeTree_build(tree, tooMany), "expected no tree over 501 leaves")
	_, ok := envelopeTreePathRoot({}, 0, SEALED_ENVELOPE_MAX_WRAPS + 1, nil)
	assert(!ok, "expected no path among 501 leaves")
	// A node never reads as a leaf: the hashes are in different domains.
	pair: [2 * ENVELOPE_TREE_HASH_SIZE]u8
	left, right := testTreeLeaf(leaves, 0), testTreeLeaf(leaves, 1)
	copy(pair[:], left[:])
	copy(pair[ENVELOPE_TREE_HASH_SIZE:], right[:])
	assert(
		envelopeTreeLeafHash(pair[:]) != envelopeTreeNodeHash(left, right),
		"expected leaves and nodes hashed apart",
	)
}

// Seals TEST_V3_PLAINTEXT from alice to carol, alice and bob (in that order) into dst.
@(private = "file")
testSealV3Three :: proc(dst: []u8) -> []u8 {
	return testSealV3(
		{
			testRecipient("carol", TEST_CAROL_ID),
			testRecipient("alice", TEST_ALICE_ID),
			testRecipient("bob", TEST_BOB_ID),
		},
		dst,
	)
}

@(private = "file")
testSealV3 :: proc(recipients: []EnvelopeRecipient, dst: []u8) -> []u8 {
	aad := testV2AAD()
	n, err := sealEnvelopeV3(
		.SenderKey,
		aad[:],
		transmute([]u8)string(TEST_V3_PLAINTEXT),
		recipients,
		testUser("alice", TEST_ALICE_ID).privateKey,
		dst,
	)
	assert(err == .None, fmt.tprintf("expected a v3 envelope, got %v", err))
	return dst[:n]
}

// The core of a whole version 3 envelope and what the server hands the recipient of the wrap at
// index with it.
@(private = "file")
testV3Split :: proc(data: []u8, index: int) -> (core: []u8, own: EnvelopeRecipientWrap) {
	envelope, err := checkEnvelopeV3Structure(data)
	assert(err == .None, fmt.tprintf("expected a valid v3 envelope, got %v", err))
	return envelope.core, testV3OwnWrap(envelope.wraps, index)
}

@(private = "file")
testV3OwnWrap :: proc(wraps: []u8, index: int) -> EnvelopeRecipientWrap {
	leaves: [SEALED_ENVELOPE_MAX_WRAPS * ENVELOPE_TREE_HASH_SIZE]u8
	leafHashes := leaves[:len(wraps) / ENVELOPE_V3_WRAP_SIZE * ENVELOPE_TREE_HASH_SIZE]
	envelopeV3LeafHashes(wraps, leafHashes)
	tree := new(EnvelopeTree, context.temp_allocator)
	assert(EnvelopeTree_build(tree, leafHashes), "expected a tree over the wraps")
	path := new([ENVELOPE_V3_PATH_MAX_BYTES]u8, context.temp_allocator)
	return {envelopeV3Wrap(wraps, index), index, EnvelopeTree_path(tree, index, path)}
}

// Opens a core with own, or a whole envelope with none, as name (id) with the test AAD.
@(private = "file")
testOpenV3As :: proc(
	data: []u8,
	own: EnvelopeRecipientWrap,
	name: string,
	id: int,
	withKEM := true,
	kind := EnvelopeKind.SenderKey,
	signer := "alice",
) -> E2EEError {
	aad := testV2AAD()
	buffer: [SEALED_ENVELOPE_CIPHERTEXT_MAX_BYTES]u8
	kem: ^mlkem.Decapsulation_Key = withKEM ? &testKEMKey(name).decapsulation : nil
	plaintext, err := openEnvelope(
		data,
		kind,
		aad[:],
		testUser(signer, TEST_ALICE_ID).publicKey,
		id,
		testEncryptionKeyPair(name),
		buffer[:],
		own,
		kem,
	)
	if err == .None {
		assert(string(plaintext) == TEST_V3_PLAINTEXT, "expected the v3 plaintext")
	} else {
		assert(plaintext == nil, "expected no plaintext with an error")
	}
	return err
}

// Offsets in a version 3 core and wrap (design 7.1).
TEST_V3_ROOT_OFFSET :: SEALED_ENVELOPE_V2_HEADER_SIZE
TEST_V3_WRAP_KEY_ID_OFFSET :: 8
TEST_V3_WRAP_KEM_OFFSET :: 16
TEST_V3_WRAP_KEY_OFFSET :: 16 + KEM_CIPHERTEXT_SIZE

@(test)
testEnvelopeV3RoundTripAndSplit :: proc(t: ^testing.T) {
	_ = t
	assert(ENVELOPE_V3_WRAP_SIZE == 1152, "expected 1152-byte wraps")
	assert(SEALED_ENVELOPE_V3_HEADER_SIZE == 101, "expected a 101-byte v3 header")
	assert(
		SEALED_ENVELOPE_V3_CORE_OVERHEAD == 193 + E2EE_TAG_SIZE,
		"expected 193 bytes and the tag around the padded plaintext",
	)
	assert(
		sealedEnvelopeV3Size(SEALED_ENVELOPE_MAX_WRAPS, VOICE_KEY_PLAINTEXT_SIZE) <=
		SEALED_ENVELOPE_MAX_BYTES,
		"expected a full room with five devices each to fit",
	)
	assert(SEALED_ENVELOPE_MAX_WRAPS == 500, "expected at most 500 wraps")
	assert(
		sealedEnvelopeV3CoreSize(DIRECT_MESSAGE_PLAINTEXT_MAX_SIZE) +
		SEALED_ENVELOPE_MAX_WRAPS * ENVELOPE_V3_WRAP_SIZE <=
		SEALED_ENVELOPE_MAX_BYTES,
		"expected the largest core to fit with them",
	)
	assert(ENVELOPE_V3_PATH_MAX_BYTES == 288, "expected 288 bytes of path at most")

	buffer := make([]u8, SEALED_ENVELOPE_MAX_BYTES, context.temp_allocator)
	data := testSealV3Three(buffer)
	assert(data[0] == 3 && data[2] == 1, "expected version 3 and ML-KEM-768")
	assert(
		len(data) == sealedEnvelopeV3Size(3, len(TEST_V3_PLAINTEXT)),
		fmt.tprintf("expected %d bytes, got %d", sealedEnvelopeV3Size(3, 32), len(data)),
	)
	envelope, err := checkEnvelopeV3Structure(data)
	assert(err == .None, fmt.tprintf("expected the structure check to pass, got %v", err))
	assert(
		envelope.wrapCount == 3 && len(envelope.wraps) == 3 * ENVELOPE_V3_WRAP_SIZE,
		"expected three wraps",
	)
	assert(
		len(envelope.core) == sealedEnvelopeV3CoreSize(len(TEST_V3_PLAINTEXT)),
		"expected the core's size",
	)
	aad := testV2AAD()
	alicePublic := testUser("alice", TEST_ALICE_ID).publicKey
	assert(
		verifySealedEnvelopeSignature(envelope, aad[:], alicePublic) == .None,
		"expected the core's signature to verify",
	)

	// A core on its own decodes, but does not say who its recipients are.
	decoded, decodeErr := decodeSealedEnvelope(envelope.core)
	assert(decodeErr == .None && decoded.wrapCount == 3, "expected the core to decode alone")
	assert(!SealedEnvelope_recipientsKnown(decoded), "expected a core not to name recipients")
	assert(!SealedEnvelope_hasRecipient(decoded, TEST_BOB_ID), "expected no recipient in a core")
	_, decodeErr = decodeSealedEnvelope(data)
	assert(decodeErr == .TrailingBytes, "expected decodeSealedEnvelope to take only a core")

	// The wraps are in order of the accounts, whatever the caller's order, and name the keys.
	names := [3]string{"alice", "bob", "carol"}
	ids := [3]int{TEST_ALICE_ID, TEST_BOB_ID, TEST_CAROL_ID}
	for name, index in names {
		assert(
			SealedEnvelope_recipientUserID(envelope, index) == ids[index],
			fmt.tprintf("expected %s's wrap at %d", name, index),
		)
		core, own := testV3Split(data, index)
		assert(
			envelopeV3WrapKeyID(own.wrap) == testKeyID(name),
			"expected the wrap to name the key",
		)
		assert(
			testOpenV3As(core, own, name, ids[index]) == .None,
			fmt.tprintf("expected %s to open the core and its wrap", name),
		)
		assert(
			testOpenV3As(data, {}, name, ids[index]) == .None,
			fmt.tprintf("expected %s to open the whole envelope", name),
		)
	}

	// One recipient: no path. 500: the first, a middle and the last open.
	data = testSealV3({testRecipient("bob", TEST_BOB_ID)}, buffer)
	core, own := testV3Split(data, 0)
	assert(len(own.path) == 0, "expected an empty path for the only wrap")
	assert(testOpenV3As(core, own, "bob", TEST_BOB_ID) == .None, "expected one wrap to open")

	many := make([]EnvelopeRecipient, SEALED_ENVELOPE_MAX_WRAPS + 1, context.temp_allocator)
	for &recipient, index in many {
		recipient = testRecipient(fmt.tprintf("member-%d", index), 100 + index)
	}
	data = testSealV3(many[:SEALED_ENVELOPE_MAX_WRAPS], buffer)
	for index in ([3]int{0, 257, SEALED_ENVELOPE_MAX_WRAPS - 1}) {
		core, own = testV3Split(data, index)
		assert(
			testOpenV3As(core, own, fmt.tprintf("member-%d", index), 100 + index) == .None,
			fmt.tprintf("expected member %d to open", index),
		)
	}
	assert(
		len(core) + len(own.wrap) + len(own.path) <=
		sealedEnvelopeV3RecipientSize(SEALED_ENVELOPE_MAX_WRAPS, len(TEST_V3_PLAINTEXT)),
		"expected the recipient's size to be the most it gets",
	)
	_, err = sealEnvelopeV3(
		.SenderKey,
		aad[:],
		transmute([]u8)string(TEST_V3_PLAINTEXT),
		many,
		testUser("alice", TEST_ALICE_ID).privateKey,
		buffer,
	)
	assert(err == .BadWrapCount, fmt.tprintf("expected BadWrapCount, got %v", err))
}

// One account with two keys (one per device later): two wraps, in order of the key IDs, and each
// key opens only its own.
@(test)
testEnvelopeV3TwoKeysOfOneAccount :: proc(t: ^testing.T) {
	_ = t
	buffer := make([]u8, SEALED_ENVELOPE_MAX_BYTES, context.temp_allocator)
	names := [2]string{"bob", "bob-second"}
	firstID, secondID := testKeyID(names[0]), testKeyID(names[1])
	if string(firstID[:]) > string(secondID[:]) {
		names = {"bob-second", "bob"}
	}
	for order in ([2][2]string{{names[0], names[1]}, {names[1], names[0]}}) {
		data := testSealV3(
			{
				testRecipient(order[0], TEST_BOB_ID),
				testRecipient("alice", TEST_ALICE_ID),
				testRecipient(order[1], TEST_BOB_ID),
			},
			buffer,
		)
		for name, index in names {
			core, own := testV3Split(data, 1 + index)
			assert(
				envelopeV3WrapKeyID(own.wrap) == testKeyID(name),
				"expected the key IDs in order",
			)
			assert(testOpenV3As(core, own, name, TEST_BOB_ID) == .None, "expected its key to open")
			assert(testOpenV3As(data, {}, name, TEST_BOB_ID) == .None, "expected it to be found")
			assert(
				testOpenV3As(core, own, names[1 - index], TEST_BOB_ID) == .UnknownWrapKey,
				"expected the account's other key not to open it",
			)
		}
	}
}

@(test)
testEnvelopeV3SealRefusals :: proc(t: ^testing.T) {
	_ = t
	buffer := make([]u8, SEALED_ENVELOPE_MAX_BYTES, context.temp_allocator)
	plaintext := transmute([]u8)string(TEST_V3_PLAINTEXT)
	seal :: proc(
		recipients: []EnvelopeRecipient,
		plaintext: []u8,
		dst: []u8,
		kind := EnvelopeKind.SenderKey,
	) -> E2EEError {
		aad := testV2AAD()
		n, err := sealEnvelopeV3(
			kind,
			aad[:],
			plaintext,
			recipients,
			testUser("alice", TEST_ALICE_ID).privateKey,
			dst,
		)
		assert(err == .None || n == 0, "expected no envelope with an error")
		return err
	}
	bob := testRecipient("bob", TEST_BOB_ID)
	alice := testRecipient("alice", TEST_ALICE_ID)
	noKEM := bob
	noKEM.kemPublicKey = nil
	assert(seal({noKEM}, plaintext, buffer) == .MissingKEMKey, "expected MissingKEMKey")
	unset: mlkem.Encapsulation_Key
	badKEM := bob
	badKEM.kemPublicKey = &unset
	assert(seal({badKEM}, plaintext, buffer) == .BadRecipientKEMKey, "expected BadRecipientKEMKey")
	assert(seal({bob, bob}, plaintext, buffer) == .DuplicateRecipient, "expected a duplicate")
	assert(
		seal({bob, alice, bob}, plaintext, buffer) == .DuplicateRecipient,
		"expected a duplicate that is not next to the first",
	)
	zeroID := bob
	zeroID.userID = 0
	assert(seal({zeroID}, plaintext, buffer) == .BadRecipientUserID, "expected a bad user ID")
	assert(seal(nil, plaintext, buffer) == .NoRecipients, "expected NoRecipients")
	large := make([]u8, SEALED_ENVELOPE_CIPHERTEXT_MAX_BYTES, context.temp_allocator)
	assert(seal({bob}, large, buffer) == .PlaintextTooLarge, "expected PlaintextTooLarge")
	assert(
		seal({bob}, plaintext, buffer[:sealedEnvelopeV3Size(1, 32) - 1]) == .BufferTooSmall,
		"expected BufferTooSmall",
	)
	assert(seal({bob}, plaintext, buffer, EnvelopeKind(9)) == .UnknownKind, "expected UnknownKind")
}

// Writes the root over data's wraps (after a core of coreLength bytes) into the core.
@(private = "file")
testV3FixRoot :: proc(data: []u8, coreLength: int) {
	wraps := data[coreLength:]
	leaves: [SEALED_ENVELOPE_MAX_WRAPS * ENVELOPE_TREE_HASH_SIZE]u8
	leafHashes := leaves[:len(wraps) / ENVELOPE_V3_WRAP_SIZE * ENVELOPE_TREE_HASH_SIZE]
	envelopeV3LeafHashes(wraps, leafHashes)
	tree := new(EnvelopeTree, context.temp_allocator)
	assert(EnvelopeTree_build(tree, leafHashes), "expected a tree over the wraps")
	root := EnvelopeTree_root(tree)
	copy(data[TEST_V3_ROOT_OFFSET:], root[:])
}

@(private = "file")
testV3SwapWraps :: proc(wraps: []u8, first, second: int) {
	swap: [ENVELOPE_V3_WRAP_SIZE]u8
	copy(swap[:], envelopeV3Wrap(wraps, first))
	copy(envelopeV3Wrap(wraps, first), envelopeV3Wrap(wraps, second))
	copy(envelopeV3Wrap(wraps, second), swap[:])
}

@(test)
testEnvelopeV3StructureCheck :: proc(t: ^testing.T) {
	_ = t
	buffer := make([]u8, SEALED_ENVELOPE_MAX_BYTES + 1, context.temp_allocator)
	data := testSealV3Three(buffer)
	CORE :: SEALED_ENVELOPE_V3_CORE_OVERHEAD + E2EE_PADDING_BLOCK
	assert(CORE == sealedEnvelopeV3CoreSize(len(TEST_V3_PLAINTEXT)), "expected one padding block")
	copied := make([]u8, len(data) + 1, context.temp_allocator)
	check :: proc(copied: []u8, data: []u8, change: proc(data: []u8)) -> E2EEError {
		modified := copied[:len(data)]
		copy(modified, data)
		change(modified)
		_, err := checkEnvelopeV3Structure(modified)
		return err
	}
	_, err := checkEnvelopeV3Structure(data[:len(data) - 1])
	assert(err == .Truncated, fmt.tprintf("expected a short wrap Truncated, got %v", err))
	copy(copied, data)
	copied[len(data)] = 0
	_, err = checkEnvelopeV3Structure(copied[:len(data) + 1])
	assert(err == .TrailingBytes, fmt.tprintf("expected TrailingBytes, got %v", err))
	_, err = checkEnvelopeV3Structure(data[:CORE])
	assert(err == .Truncated, fmt.tprintf("expected a core alone Truncated, got %v", err))
	_, err = checkEnvelopeV3Structure(buffer[:SEALED_ENVELOPE_MAX_BYTES + 1])
	assert(err == .TooLarge, fmt.tprintf("expected TooLarge, got %v", err))
	_, err = checkEnvelopeV3Structure(nil)
	assert(err == .Truncated, fmt.tprintf("expected nothing Truncated, got %v", err))

	// Every wrap byte is under the root, and so is the root itself.
	for offset := CORE; offset < len(data); offset += 97 {
		copy(copied, data)
		copied[offset] ~= 1
		_, err = checkEnvelopeV3Structure(copied[:len(data)])
		assert(
			err == .BadWrapRoot || err == .BadWrapOrder || err == .BadRecipientUserID,
			fmt.tprintf("expected a change at %d refused, got %v", offset, err),
		)
	}
	assert(check(copied, data, proc(data: []u8) {
			data[CORE + ENVELOPE_V3_WRAP_SIZE + TEST_V3_WRAP_KEM_OFFSET + 5] ~= 1
		}) == .BadWrapRoot, "expected a changed ML-KEM ciphertext refused")
	assert(check(copied, data, proc(data: []u8) {data[len(data) - 1] ~= 1}) == .BadWrapRoot,
		"expected a changed wrapped key refused")
	assert(check(copied, data, proc(data: []u8) {data[TEST_V3_ROOT_OFFSET + 31] ~= 1}) ==
		.BadWrapRoot, "expected a changed root refused")

	// The order is checked on its own: a sender could put a root over any order.
	assert(check(copied, data, proc(data: []u8) {
			testV3SwapWraps(data[CORE:], 0, 1)
			testV3FixRoot(data, CORE)
		}) == .BadWrapOrder, "expected swapped wraps refused")
	assert(check(copied, data, proc(data: []u8) {
			copy(envelopeV3Wrap(data[CORE:], 1), envelopeV3Wrap(data[CORE:], 0))
			testV3FixRoot(data, CORE)
		}) == .BadWrapOrder, "expected the same wrap twice refused")
	assert(check(copied, data, proc(data: []u8) {
			// The same account and key, but another ciphertext.
			copy(envelopeV3Wrap(data[CORE:], 1)[:16], envelopeV3Wrap(data[CORE:], 0)[:16])
			testV3FixRoot(data, CORE)
		}) == .BadWrapOrder, "expected one key twice refused")
	assert(check(copied, data, proc(data: []u8) {
			// One account, the higher key ID first.
			first, second := envelopeV3Wrap(data[CORE:], 0), envelopeV3Wrap(data[CORE:], 1)
			copy(second[:8], first[:8])
			first[8], second[8] = 2, 1
			testV3FixRoot(data, CORE)
		}) == .BadWrapOrder, "expected key IDs out of order refused")
	assert(check(copied, data, proc(data: []u8) {
			first, second := envelopeV3Wrap(data[CORE:], 0), envelopeV3Wrap(data[CORE:], 1)
			copy(second[:8], first[:8])
			first[8], second[8] = 1, 2
			testV3FixRoot(data, CORE)
		}) == .None, "expected two keys of one account in order accepted")
	for bad in ([2]i64{0, -1}) {
		copy(copied, data)
		endian.unchecked_put_u64le(copied[CORE:CORE + 8], u64(bad))
		testV3FixRoot(copied[:len(data)], CORE)
		_, err = checkEnvelopeV3Structure(copied[:len(data)])
		assert(err == .BadRecipientUserID, fmt.tprintf("expected user %d refused: %v", bad, err))
	}

	assert(check(copied, data, proc(data: []u8) {data[2] = 2}) == .UnsupportedKEMAlgorithm,
		"expected an unknown KEM algorithm refused")
	assert(check(copied, data, proc(data: []u8) {data[1] = 0}) == .UnknownKind,
		"expected an unknown kind refused")
	assert(check(copied, data, proc(data: []u8) {data[35] = 0}) == .BadWrapCount,
		"expected zero wraps refused")
	assert(check(copied, data, proc(data: []u8) {data[36] = 2}) == .BadWrapCount,
		"expected 514 wraps refused")
	assert(check(copied, data, proc(data: []u8) {data[35] = 2}) == .TrailingBytes,
		"expected a wrap more than the core counts refused")

	// The server takes no older envelope any more.
	older := testSealV2Three(buffer)
	_, err = checkEnvelopeV3Structure(older)
	assert(err == .UnsupportedVersion, fmt.tprintf("expected v2 UnsupportedVersion, got %v", err))
	older = testSealVectorDirectMessage(buffer)
	_, err = checkEnvelopeV3Structure(older)
	assert(err == .UnsupportedVersion, fmt.tprintf("expected v1 UnsupportedVersion, got %v", err))
}

@(test)
testEnvelopeV3OpenRefusals :: proc(t: ^testing.T) {
	_ = t
	buffer := make([]u8, SEALED_ENVELOPE_MAX_BYTES, context.temp_allocator)
	data := testSealV3Three(buffer)
	core, bob := testV3Split(data, 1)
	_, carol := testV3Split(data, 2)
	open :: proc(core: []u8, own: EnvelopeRecipientWrap) -> E2EEError {
		return testOpenV3As(core, own, "bob", TEST_BOB_ID)
	}
	expect :: proc(got, wanted: E2EEError, what: string) {
		assert(got == wanted, fmt.tprintf("%s: expected %v, got %v", what, wanted, got))
	}
	expect(open(core, bob), .None, "bob")
	expect(
		testOpenV3As(core, bob, "bob", TEST_BOB_ID, withKEM = false),
		.MissingKEMKey,
		"no ML-KEM key",
	)
	expect(open(core, {}), .NoWrapForRecipient, "a core without a wrap")
	expect(open(core, carol), .WrongWrapRecipient, "carol's wrap with its own path")
	expect(open(core, {bob.wrap, 2, bob.path}), .BadWrapRoot, "another position")
	expect(open(core, {bob.wrap, -1, bob.path}), .BadWrapRoot, "a negative position")
	expect(open(core, {bob.wrap, 3, bob.path}), .BadWrapRoot, "a position past the wraps")
	expect(open(core, {bob.wrap, 1, carol.path}), .BadWrapRoot, "another path")
	expect(open(core, {bob.wrap, 1, nil}), .BadWrapRoot, "no path")
	expect(open(core, {bob.wrap, 1, bob.path[:63]}), .BadWrapRoot, "a cut path")
	expect(open(core, {bob.wrap[:1151], 1, bob.path}), .BadWrapSize, "a short wrap")
	expect(open(core, {bob.wrap[8:], 1, bob.path}), .BadWrapSize, "a version 2 sized wrap")
	expect(
		testOpenV3As(core, bob, "bob", TEST_BOB_ID, kind = .VoiceKey),
		.WrongKind,
		"another kind",
	)
	expect(
		testOpenV3As(core, bob, "bob", TEST_BOB_ID, signer = "mallory"),
		.BadSignature,
		"another signer",
	)
	expect(testOpenV3As(data, {}, "dave", TEST_DAVE_ID), .NoWrapForRecipient, "no wrap for dave")
	expect(testOpenV3As(data, bob, "bob", TEST_BOB_ID), .TrailingBytes, "a whole one and a wrap")
	expect(open(core[:len(core) - 1], bob), .Truncated, "a cut core")

	// Bob made a new key since: the wrap says which one it was made for, and nothing is tried.
	expect(testOpenV3As(core, bob, "carol", TEST_BOB_ID), .UnknownWrapKey, "another key, split")
	expect(testOpenV3As(data, {}, "carol", TEST_BOB_ID), .UnknownWrapKey, "another key, whole")

	// Every byte of the core is under the signature, every byte of the wrap under the root.
	modified := make([]u8, len(data), context.temp_allocator)
	for offset in 0 ..< len(core) {
		copy(modified, data)
		modified[offset] ~= 1
		err := open(modified[:len(core)], bob)
		assert(err != .None, fmt.tprintf("expected a change at core byte %d refused", offset))
	}
	for offset := 0; offset < ENVELOPE_V3_WRAP_SIZE; offset += 7 {
		changed: [ENVELOPE_V3_WRAP_SIZE]u8
		copy(changed[:], bob.wrap)
		changed[offset] ~= 1
		expect(open(core, {changed[:], 1, bob.path}), .BadWrapRoot, "a changed wrap")
	}

	// Below the signature, as a sender who tampers with its own envelope could: the root and the
	// signature are made again after the change.
	resign :: proc(data: []u8, coreLength: int) {
		testV3FixRoot(data, coreLength)
		aad := testV2AAD()
		testResign(
			data[:coreLength],
			ENVELOPE_V3_SIGNATURE_DOMAIN,
			aad[:],
			testUser("alice", TEST_ALICE_ID).privateKey,
		)
	}
	tampered :: proc(modified, data: []u8, coreLength: int) -> (wraps: []u8) {
		copy(modified, data)
		return modified[coreLength:]
	}
	{
		wraps := tampered(modified, data, len(core))
		envelopeV3Wrap(wraps, 1)[TEST_V3_WRAP_KEM_OFFSET + 100] ~= 1
		resign(modified, len(core))
		expect(open(modified[:len(core)], testV3OwnWrap(wraps, 1)), .BadWrap, "ML-KEM ciphertext")
		expect(open(modified, {}), .BadWrap, "ML-KEM ciphertext, whole")
		carolErr := testOpenV3As(
			modified[:len(core)],
			testV3OwnWrap(wraps, 2),
			"carol",
			TEST_CAROL_ID,
		)
		expect(carolErr, .None, "carol's wrap untouched")
	}
	{
		wraps := tampered(modified, data, len(core))
		envelopeV3Wrap(wraps, 1)[TEST_V3_WRAP_KEY_OFFSET] ~= 1
		resign(modified, len(core))
		expect(open(modified[:len(core)], testV3OwnWrap(wraps, 1)), .BadWrap, "wrapped key")
	}
	{
		// Alice's wrap under bob's name: the wrap key binds the recipient's keys.
		wraps := tampered(modified, data, len(core))
		wrap := envelopeV3Wrap(wraps, 1)
		copy(wrap[16:], envelopeV3Wrap(wraps, 0)[16:])
		resign(modified, len(core))
		expect(open(modified[:len(core)], testV3OwnWrap(wraps, 1)), .BadWrap, "another's wrap")
	}
	{
		// Wraps out of order open for nobody who sees them all.
		wraps := tampered(modified, data, len(core))
		testV3SwapWraps(wraps, 1, 2)
		resign(modified, len(core))
		expect(open(modified, {}), .BadWrapOrder, "swapped wraps")
	}
	{
		tampered(modified, data, len(core))
		for index in 3 ..< 3 + ENCRYPTION_PUBLIC_KEY_SIZE {
			modified[index] = 0
		}
		resign(modified, len(core))
		expect(open(modified[:len(core)], bob), .BadEphemeralKey, "a zero ephemeral key")
	}
	{
		tampered(modified, data, len(core))
		modified[len(core) - AUTH_SIGNATURE_SIZE - 1] ~= 1
		resign(modified, len(core))
		expect(open(modified[:len(core)], bob), .BadCiphertext, "a changed body")
	}
	{
		// The core commits to another key than the wraps carry. The server cannot tell, so every
		// recipient refuses it, whole or split.
		tampered(modified, data, len(core))
		commitment := messageKeyCommitment(MessageKey(testLabel("haychat-e2ee-test-other-key")))
		copy(modified[SEALED_ENVELOPE_V3_HEADER_SIZE - KEY_COMMITMENT_SIZE:], commitment[:])
		resign(modified, len(core))
		_, structureErr := checkEnvelopeV3Structure(modified)
		expect(structureErr, .None, "another key's commitment, the server's check")
		expect(open(modified[:len(core)], bob), .BadKeyCommitment, "another key's commitment")
		expect(open(modified, {}), .BadKeyCommitment, "another key's commitment, whole")
	}
	{
		// A signed root of zeros, which is also what a path of the wrong length leads to.
		tampered(modified, data, len(core))
		root := modified[SEALED_ENVELOPE_V2_HEADER_SIZE:][:ENVELOPE_TREE_HASH_SIZE]
		for &value in root {
			value = 0
		}
		aad := testV2AAD()
		testResign(
			modified[:len(core)],
			ENVELOPE_V3_SIGNATURE_DOMAIN,
			aad[:],
			testUser("alice", TEST_ALICE_ID).privateKey,
		)
		short := EnvelopeRecipientWrap{bob.wrap, bob.position, nil}
		expect(open(modified[:len(core)], short), .BadWrapRoot, "a zero root and no path")
	}
	// A whole envelope has exactly its wraps after the core.
	longer := make([]u8, len(data) + 1, context.temp_allocator)
	copy(longer, data)
	expect(open(longer, {}), .TrailingBytes, "a byte after a whole envelope")
	expect(open(data[:len(data) - 1], {}), .Truncated, "a whole envelope cut short")
	// A signature under another version's label.
	for domain in ([2]string{ENVELOPE_SIGNATURE_DOMAIN, ENVELOPE_V2_SIGNATURE_DOMAIN}) {
		tampered(modified, data, len(core))
		aad := testV2AAD()
		alicePrivate := testUser("alice", TEST_ALICE_ID).privateKey
		testResign(modified[:len(core)], domain, aad[:], alicePrivate)
		expect(open(modified[:len(core)], bob), .BadSignature, "another version's label")
	}
}

// What was stored before protocol 49 keeps opening through the same procedures: a version 2
// envelope whole and split (its wrap has no position and no path), and with a key it was not made
// for it fails at the wrap, since it does not name one.
@(test)
testEnvelopeV2StillOpens :: proc(t: ^testing.T) {
	_ = t
	buffer := make([]u8, SEALED_ENVELOPE_MAX_BYTES, context.temp_allocator)
	data := testSealV2Three(buffer)
	core, wrap := testV2Split(data, TEST_BOB_ID)
	assert(testOpenV3As(data, {}, "bob", TEST_BOB_ID) == .None, "expected a whole v2 to open")
	assert(testOpenV3As(core, {wrap = wrap}, "bob", TEST_BOB_ID) == .None, "expected v2 split")
	err := testOpenV3As(core, {wrap = wrap}, "carol", TEST_BOB_ID)
	assert(err == .BadWrap, fmt.tprintf("expected another key to fail the wrap, got %v", err))
}

// The KAT_DM_V3_ENVELOPE vector: alice's direct message to bob as a version 3 envelope, every
// random input from a label.
@(test)
testDirectMessageEnvelopeV3Vector :: proc(t: ^testing.T) {
	_ = t
	fields := testDirectMessageFields()
	aad := makeDirectMessageAAD(fields)
	plaintext: [DIRECT_MESSAGE_PLAINTEXT_MAX_SIZE]u8
	plaintextLength, encodeOK := encodeSealedDirectMessagePlaintext("hello, bob", plaintext[:])
	assert(encodeOK, "expected the vector plaintext to encode")
	randomness: EnvelopeV2Randomness
	defer EnvelopeV2Randomness_wipe(&randomness)
	randomness.messageKey = MessageKey(testLabel("haychat-e2ee-test-dm-v3-message-key"))
	randomness.ephemeralPrivateKey = EncryptionPrivateKeyBytes(
		testLabel("haychat-e2ee-test-dm-v3-ephemeral"),
	)
	nonceLabel := testLabel("haychat-e2ee-test-dm-v3-nonce")
	copy(randomness.nonce[:], nonceLabel[:E2EE_NONCE_SIZE])
	for index in 0 ..< 2 {
		randomness.kem[index] = KEMEncapsulationRandomness(
			testLabel(fmt.tprintf("haychat-e2ee-test-dm-v3-kem-%d", index)),
		)
	}
	buffer: [SEALED_DIRECT_MESSAGE_ENVELOPE_MAX_BYTES]u8
	n, err := sealEnvelopeV3WithRandomness(
		.DirectMessage,
		aad[:],
		plaintext[:plaintextLength],
		{testRecipient("bob", TEST_BOB_ID), testRecipient("alice", TEST_ALICE_ID)},
		testUser("alice", TEST_ALICE_ID).privateKey,
		&randomness,
		buffer[:],
	)
	assert(err == .None, fmt.tprintf("expected the v3 vector envelope to seal, got %v", err))
	data := buffer[:n]
	expectedBuffer: [SEALED_DIRECT_MESSAGE_ENVELOPE_MAX_BYTES]u8
	expected := testHex(KAT_DM_V3_ENVELOPE, expectedBuffer[:])
	assert(
		string(data) == string(expected),
		fmt.tprintf("expected the v3 envelope vector (%d bytes, got %d)", len(expected), n),
	)
	assert(n == 2769, fmt.tprintf("expected a short message of 2769 bytes, got %d", n))
	assert(
		verifyDirectMessageEnvelope(data, fields) == .None,
		"expected the server's check to pass on the vector",
	)
	commitment := messageKeyCommitment(randomness.messageKey)
	assert(testHexEqual(commitment[:], KAT_DM_V3_KEY_COMMITMENT), "expected the commitment vector")
	assert(messageKeyIsCommitted(randomness.messageKey, commitment), "expected the key's own")
	commitment[31] ~= 1
	assert(!messageKeyIsCommitted(randomness.messageKey, commitment), "expected another's refused")
	userIDs := [2]int{TEST_ALICE_ID, TEST_BOB_ID}
	for name, index in ([2]string{"alice", "bob"}) {
		opened, openErr := openDirectMessage(
			data,
			fields,
			userIDs[index],
			testEncryptionKeyPair(name),
			ownKEMKey = &testKEMKey(name).decapsulation,
		)
		assert(openErr == .None, fmt.tprintf("expected %s to open it, got %v", name, openErr))
		assert(opened.content == "hello, bob", "expected the vector's content")
		SealedDirectMessagePlaintext_deinit(&opened)
	}
}

// Who a version 3 direct message, forward and voice key may be for: the wraps say it, one or
// several for each account.
@(test)
testEnvelopeV3Recipients :: proc(t: ^testing.T) {
	_ = t
	buffer := make([]u8, SEALED_ENVELOPE_MAX_BYTES, context.temp_allocator)
	alice := testUser("alice", TEST_ALICE_ID)
	aliceWrap := testRecipient("alice", TEST_ALICE_ID)
	bobWrap := testRecipient("bob", TEST_BOB_ID)
	secondWrap := testRecipient("bob-second", TEST_BOB_ID)
	carolWrap := testRecipient("carol", TEST_CAROL_ID)
	check :: proc(
		what: string,
		wanted: E2EEError,
		recipients: []EnvelopeRecipient,
		buffer: []u8,
	) {
		fields := testDirectMessageFields()
		aad := makeDirectMessageAAD(fields)
		n, err := sealEnvelopeV3(
			.DirectMessage,
			aad[:],
			transmute([]u8)string(TEST_V3_PLAINTEXT),
			recipients,
			testUser("alice", TEST_ALICE_ID).privateKey,
			buffer,
		)
		assert(err == .None, fmt.tprintf("%s: expected an envelope, got %v", what, err))
		err = verifyDirectMessageEnvelope(buffer[:n], fields)
		assert(err == wanted, fmt.tprintf("%s: expected %v, got %v", what, wanted, err))
	}
	check("both sides", .None, {aliceWrap, bobWrap}, buffer)
	check("two keys of bob", .None, {aliceWrap, bobWrap, secondWrap}, buffer)
	check("only bob", .WrongRecipients, {bobWrap}, buffer)
	check("only bob twice", .WrongRecipients, {bobWrap, secondWrap}, buffer)
	check("only alice", .WrongRecipients, {aliceWrap}, buffer)
	check("carol too", .WrongRecipients, {aliceWrap, bobWrap, carolWrap}, buffer)
	check("carol for bob", .WrongRecipients, {aliceWrap, carolWrap}, buffer)

	forward := RoomKeyForwardAADFields {
		serverIdentityPublicKey = testServerPublicKey(),
		roomID                  = TEST_ROOM_ID,
		epoch                   = 3,
		senderUserID            = TEST_DAVE_ID,
		forwarderUserID         = TEST_ALICE_ID,
		recipientUserID         = TEST_BOB_ID,
	}
	forwardAAD := makeRoomKeyForwardAAD(forward)
	forwardCases := [?]struct {
		recipients: []EnvelopeRecipient,
		wanted:     E2EEError,
	} {
		{{bobWrap}, .None},
		{{bobWrap, secondWrap}, .None},
		{{bobWrap, carolWrap}, .WrongRecipients},
		{{carolWrap}, .WrongRecipients},
	}
	for forwardCase, index in forwardCases {
		n, err := sealEnvelopeV3(
			.RoomKeyForward,
			forwardAAD[:],
			transmute([]u8)string(TEST_V3_PLAINTEXT),
			forwardCase.recipients,
			alice.privateKey,
			buffer,
		)
		assert(err == .None, fmt.tprintf("expected forward %d to seal, got %v", index, err))
		envelope, structureErr := checkEnvelopeV3Structure(buffer[:n])
		assert(structureErr == .None, "expected the forward's structure to pass")
		err = verifyRoomKeyForwardEnvelope(envelope, forward, alice.publicKey)
		assert(
			err == forwardCase.wanted,
			fmt.tprintf("forward %d: expected %v, got %v", index, forwardCase.wanted, err),
		)
	}
}
