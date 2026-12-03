"""Private evaluation only. Validate exact public model bytes and actual inference.
Do not unpickle arbitrary model objects; checkpoint must match the published digest,
and PyTorch loads tensors only. Export official Alibaba RetouchingNet, no retraining."""
import hashlib
import gzip
from pathlib import Path
import sys
import tempfile
import urllib.request
import numpy as np
import torch
import onnxruntime as ort
from ai_edge_litert.interpreter import Interpreter

ROOT = Path(__file__).resolve().parents[2]
DEST = ROOT / "app/android/app/src/main/assets/grains"
DEST.mkdir(parents=True, exist_ok=True)
torch.set_num_threads(4)

def download(url):
    with urllib.request.urlopen(url,timeout=240) as r:
        return r.read()

def checked(data,sha):
    actual=hashlib.sha256(data).hexdigest()
    if actual!=sha:
        raise RuntimeError(f"Model checksum mismatch: {actual} != {sha}")
    return data

def tflite_test(name, data, shape, out_shape):
    p=DEST/name
    p.write_bytes(data)
    it=Interpreter(model_path=str(p),num_threads=4)
    it.allocate_tensors()
    i,o=it.get_input_details()[0],it.get_output_details()[0]
    assert tuple(i["shape"])==shape and i["dtype"]==np.float32
    assert tuple(o["shape"])==out_shape and o["dtype"]==np.float32
    x=np.zeros(shape,np.float32)
    x[:,50:100,50:100,0]=.7
    it.set_tensor(i["index"],x)
    it.invoke()
    y=it.get_tensor(o["index"])
    assert np.isfinite(y).all()
    if name=="selfie_multiclass_256x256.tflite":
        print("MediaPipe raw logits",float(y.min()),float(y.max()))
        assert y.min()<0 or y.max()>1, "Pinned model unexpectedly returned probability-like values"
        y=np.exp(y-y.max(axis=-1,keepdims=True))
        y=y/y.sum(axis=-1,keepdims=True)
        assert np.allclose(y.sum(axis=-1),1,atol=1e-6)
        assert np.isfinite(y).all()
    assert y.min()>=-.01 and y.max()<=1.01
    print("REAL model inference",name,"shape",y.shape,"range",float(y.min()),float(y.max()))

base="https://huggingface.co/ellyxeo/skin-retouch-gpu/resolve/main/"
tflite_test("skin-blemish-768-gpu.tflite",
    checked(gzip.decompress(download(base+"skin-blemish-768-gpu.tflite.gz")),
    "8dce541ec9c75fec40e85433832b4c781b9b7d7f23dfcbc93635bd222fdccfc5"),
    (1,768,768,3),(1,768,768,1))
tflite_test("selfie_multiclass_256x256.tflite",checked(download(
    "https://storage.googleapis.com/mediapipe-models/image_segmenter/selfie_multiclass_256x256/float32/latest/selfie_multiclass_256x256.tflite"),
    "c6748b1253a99067ef71f7e26ca71096cd449baefa8f101900ea23016507e0e0"),
    (1,256,256,3),(1,256,256,6))

rev="d5e038e15ac9166ba23091c07265b165b8b5543e"
prefix="https://raw.githubusercontent.com/modelscope/modelscope/"+rev+"/"
checkpoint_sha="c9e1388b19d9334c90db08308c86de208f535920ee381ae8a9cb63484a78351a"
with tempfile.TemporaryDirectory() as tmp:
    tmp=Path(tmp)
    # A minimal package namespace prevents importing the large ModelScope runtime.
    for path in ["modelscope","modelscope/models","modelscope/models/cv",
                 "modelscope/models/cv/skin_retouching",
                 "modelscope/models/cv/skin_retouching/inpainting_model"]:
        p=tmp/path
        p.mkdir(parents=True,exist_ok=True)
        (p/"__init__.py").write_text("")
    for name in ["inpainting_model/inpainting_unet.py","inpainting_model/gconv.py","weights_init.py"]:
        rel="modelscope/models/cv/skin_retouching/"+name
        (tmp/rel).write_bytes(download(prefix+rel))
    sys.path.insert(0,str(tmp))
    from modelscope.models.cv.skin_retouching.inpainting_model.inpainting_unet import RetouchingNet
    urls=[
        "https://modelscope.cn/models/damo/cv_unet_skin_retouching_torch/resolve/v1.0.4/joint_20210926.pth",
        "https://media.githubusercontent.com/media/aoguai/skin-retouching-onnxruntime/36bf4aa9b334957806b65f8eaf7a319aedd45dd3/joint_20210926.pth",
    ]
    for url in urls:
        try:
            data=checked(download(url),checkpoint_sha)
            break
        except Exception as e:
            print("Checkpoint source rejected:",url,type(e).__name__,str(e)[:200])
    else:
        raise RuntimeError("No source supplied the exact expected original checkpoint")
    ck=tmp/"joint.pth"
    ck.write_bytes(data)
    del data
    state=torch.load(ck,map_location="cpu",weights_only=True)
    net=RetouchingNet(in_channels=4,out_channels=3,init_weights=False)
    net.load_state_dict(state["inpainting_net"],strict=True)
    del state
    net.eval()
    image=torch.zeros(1,3,576,576)
    image[:,0]=.15
    image[:,1]=-.1
    image[:,2]=-.2
    keep=torch.ones(1,1,576,576)
    keep[:,:,270:290,270:290]=0
    masked=image*keep
    model=DEST/"abpn-inpaint.onnx"
    with torch.no_grad():
        original=net(masked,keep).numpy()
        torch.onnx.export(net,(masked,keep),str(model),input_names=["image","mask"],
            output_names=["inpainted"],opset_version=17,do_constant_folding=True,dynamo=False)
    del net
    options=ort.SessionOptions()
    options.intra_op_num_threads=4
    options.inter_op_num_threads=1
    session=ort.InferenceSession(str(model),sess_options=options,providers=["CPUExecutionProvider"])
    predicted=session.run(["inpainted"],{"image":masked.numpy(),"mask":keep.numpy()})[0]
    assert predicted.shape==(1,3,576,576) and np.isfinite(predicted).all()
    assert predicted.min()>=-1.01 and predicted.max()<=1.01
    assert np.max(np.abs(predicted-original))<.002,"ONNX export deviates from original trained network"
    out=masked.numpy()+predicted*(1-keep.numpy())
    assert np.array_equal(out[:,:,0:200,:],image.numpy()[:,:,0:200,:])
    assert np.max(np.abs(out-image.numpy()))>1e-4
    print("REAL Alibaba original RetouchingNet inference passed; max export error",float(np.max(np.abs(predicted-original))))
    (DEST/"abpn-inpaint.onnx.sha256").write_text(hashlib.sha256(model.read_bytes()).hexdigest())
    (DEST/"ABPN-HEAL-NOTICE.txt").write_text("Alibaba DAMO Academy original RetouchingNet; ModelScope source "+rev+"; checkpoint SHA256 "+checkpoint_sha+". MediaPipe selfie multiclass model by Google. Private evaluation, commercial rights review required. No whitening.\n")
