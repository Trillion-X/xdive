"""Faces for know-who-is-in-this: SCRFD finds them, ArcFace (w600k_r50) makes the 512-number print. The two ONNX models are
insightface's buffalo_l pack (det_10g.onnx, w600k_r50.onnx); BUFFALO_L names its folder (default ~/.insightface/models/buffalo_l).
find(rgb) answers rows [x1, y1, x2, y2, score, 10 landmark coordinates]; print_of(rgb, row) answers the 512 numbers, unit length."""

import os

import cv2
import numpy as np
import onnxruntime as ort

FOLDER = os.environ.get("BUFFALO_L", os.path.expanduser("~/.insightface/models/buffalo_l"))
TEMPLATE = np.array(
    [[38.2946, 51.6963], [73.5318, 51.5014], [56.0252, 71.7366], [41.5493, 92.3655], [70.7299, 92.2041]], np.float32
)


def nms(rows, threshold=0.4):
    x1, y1, x2, y2, score = rows[:, 0], rows[:, 1], rows[:, 2], rows[:, 3], rows[:, 4]
    area = (x2 - x1 + 1) * (y2 - y1 + 1)
    order, keep = score.argsort()[::-1], []
    while order.size:
        i = order[0]
        keep.append(i)
        w = np.maximum(0, np.minimum(x2[i], x2[order[1:]]) - np.maximum(x1[i], x1[order[1:]]) + 1)
        h = np.maximum(0, np.minimum(y2[i], y2[order[1:]]) - np.maximum(y1[i], y1[order[1:]]) + 1)
        order = order[1:][w * h / (area[i] + area[order[1:]] - w * h) <= threshold]
    return keep


class Faces:
    def __init__(self, models=None):
        models = models or {}
        options = ort.SessionOptions()
        options.intra_op_num_threads = 2
        self.detector = ort.InferenceSession(
            models.get("detector") or os.path.join(FOLDER, "det_10g.onnx"), options, providers=["CPUExecutionProvider"]
        )
        self.recognizer = ort.InferenceSession(
            models.get("recognizer") or os.path.join(FOLDER, "w600k_r50.onnx"),
            options,
            providers=["CPUExecutionProvider"],
        )

    def find(self, rgb, threshold=0.5, side=640):
        """Faces in an RGB picture (H, W, 3 uint8), the whole picture searched once at 640 px."""
        height, width = rgb.shape[:2]
        scale = min(side / height, side / width)
        board = np.zeros((side, side, 3), np.uint8)
        board[: int(height * scale), : int(width * scale)] = cv2.resize(rgb, (int(width * scale), int(height * scale)))
        blob = cv2.dnn.blobFromImage(board, 1 / 128, (side, side), (127.5, 127.5, 127.5), swapRB=False)
        out = self.detector.run(None, {self.detector.get_inputs()[0].name: blob})
        rows = []
        for i, stride in enumerate((8, 16, 32)):
            score, box, mark = (
                out[i].reshape(-1),
                out[i + 3].reshape(-1, 4) * stride,
                out[i + 6].reshape(-1, 10) * stride,
            )
            cells = side // stride
            grid = np.repeat(
                np.stack(np.mgrid[:cells, :cells][::-1], -1).reshape(-1, 2).astype(np.float32) * stride, 2, axis=0
            )
            hit = score >= threshold
            if not hit.any():
                continue
            at = grid[hit]
            rows.append(
                np.hstack(
                    [
                        at - box[hit][:, :2],
                        at + box[hit][:, 2:],
                        score[hit][:, None],
                        np.concatenate([at + mark[hit][:, j : j + 2] for j in range(0, 10, 2)], 1),
                    ]
                )
            )
        if not rows:
            return np.zeros((0, 15), np.float32)
        rows = np.vstack(rows)
        rows = rows[nms(rows)]
        rows[:, [0, 1, 2, 3]] /= scale
        rows[:, 5:] /= scale
        return rows

    def print_of(self, rgb, row):
        """The 512-number print of one found face."""
        points = np.array(row[5:15], np.float32).reshape(5, 2)
        matrix, _ = cv2.estimateAffinePartial2D(points, TEMPLATE, method=cv2.LMEDS)
        aligned = cv2.warpAffine(rgb, matrix, (112, 112), borderValue=0)
        blob = cv2.dnn.blobFromImage(aligned, 1 / 127.5, (112, 112), (127.5, 127.5, 127.5), swapRB=False)
        vector = self.recognizer.run(None, {self.recognizer.get_inputs()[0].name: blob})[0][0].astype(np.float64)
        return vector / np.linalg.norm(vector)
